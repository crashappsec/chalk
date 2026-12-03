## Copyright (c) 2026, Crash Override, Inc.
## This file is part of Chalk (see https://crashoverride.com/docs/chalk).

## Collect images before a build or push, inside the policy error boundary.
import std/[os, strutils]
import ".."/[policy/engine, types, utils/git, utils/tables]
import "."/[exe, git as dockerGit, ids, inspect, policy_subjects, scan]

export engine

proc buildInfo(ctx: DockerInvocation): ChalkDict =
  var platforms: seq[string]
  for p in ctx.platforms:
    platforms.add($p)
  result = ChalkDict()
  result["command"] = pack("build")
  result["dockerfile_path"] = pack(ctx.dockerFileLoc)
  result["context"] = pack(ctx.foundContext)
  result["tags"] = pack(ctx.foundTags.asRepoTag())
  result["platforms"] = pack(platforms)

proc pushInfo(ctx: DockerInvocation): ChalkDict =
  result = ChalkDict()
  result["command"] = pack("push")
  result["tags"] = pack(@[ctx.foundImage])

proc gitOriginRepo*(path: string): string =
  ## the same origin chalk reports as ORIGIN_URI for `path`
  try:
    let worktree = gitDiscoverWorkTree(path)
    if worktree != "":
      return normalizeRepo(gitCollect(worktree, collectTags = false).originUri)
  except CatchableError:
    warn("policy: could not read git origin of " & path & ": " & getCurrentExceptionMsg())
  return ""

proc commandRepo(ctx: DockerInvocation): string =
  ## Repository of the build context, or of the working directory for push,
  ## falling back to the CI job's repository.
  # build fields are case fields: reading them on push raises FieldDefect,
  # which the resolver's CatchableError handler does not catch
  # (https://github.com/crashappsec/chalk/issues/776)
  case ctx.cmd
  of DockerCmd.build:
    if ctx.gitContext != nil:
      result = normalizeRepo(ctx.gitContext.remoteUrl)
    elif isGitContext(ctx.foundContext):
      # a failure before the git context was processed
      result = normalizeRepo(ctx.foundContext)
    elif ctx.foundContext notin ["", "-"] and "://" notin ctx.foundContext:
      result = gitOriginRepo(ctx.foundContext.resolvePath())
  of DockerCmd.push:
    result = gitOriginRepo(getCurrentDir())
  else:
    discard
  if result == "":
    result = repoFromEnv()

proc repoResolver(ctx: DockerInvocation): PolicyRepoResolver =
  return proc(): string = ctx.commandRepo()

proc repoPathResolver*(): proc(dir: string): Option[string] =
  ## `PolicyInput.repoPath`: a directory within the git work tree it is in,
  ## unless that is a checkout of another repository than the CI job's
  var paths = initTable[string, Option[string]]()
  let ciRepo = repoFromEnv()
  return proc(dir: string): Option[string] =
    if dir in paths:
      return paths[dir]
    result = none(string)
    # libgit2 reports the work tree with symlinks resolved; `dir` must be
    # too, or a symlinked workspace relativizes to `../..` and no manifest
    # matches, letting every vulnerable dependency through
    var real = dir
    try:
      real = expandFilename(dir)
    except OSError:
      trace("policy: could not resolve " & dir & ": " & getCurrentExceptionMsg())
    let worktree = gitDiscoverWorkTree(real)
    if worktree != "":
      let origin = gitOriginRepo(worktree)
      if ciRepo != "" and origin != ciRepo:
        trace("policy: " & dir & " is in a checkout of " & origin & ", not " & ciRepo)
      else:
        let path = real.relativePath(worktree)
        if path == ".":
          result = some("")
        elif path.startsWith(".."):
          trace("policy: " & dir & " resolves outside its work tree " & worktree)
        else:
          result = some(path)
    paths[dir] = result

proc isImageContext*(value: string): bool =
  ## named contexts that are images or other stages, which image rules check
  value.startsWith("docker-image://") or value.startsWith("container-image://") or
    value.startsWith("docker://") or value.startsWith("oci-layout://") or
    value.startsWith("target:")

proc localDir*(path: string): string =
  ## `path` when it is a local directory, as opposed to a URL or a stdin context
  if path in ["", "-"] or "://" in path or isImageContext(path) or isGitContext(path):
    return ""
  let resolved = path.resolvePath()
  if resolved.dirExists():
    return resolved
  return ""

proc contextError*(what, value: string): PolicyFinding =
  newSubjectFinding("", "error", value, what & " cannot be checked by build context rules")

proc buildArgIsTrue(ctx: DockerInvocation, name: string): bool =
  ## Whether build arg `name` is set to anything BuildKit may read as true.
  ## `--build-arg NAME` without a value takes it from the environment.
  if ctx.foundBuildArgs == nil or name notin ctx.foundBuildArgs:
    return false
  var value = ctx.foundBuildArgs[name]
  if value == "":
    value = getEnv(name)
  return value notin ["", "0", "f", "F", "false", "FALSE", "False"]

proc buildsCheckout(ctx: DockerInvocation, input: var PolicyInput): bool =
  ## Whether docker can build the git context from chalk's checkout rather
  ## than fetching it again, which keeps the build to the commit the rules
  ## inspected. The checkout has neither submodules nor `.git`, which
  ## BuildKit's git source provides, so then BuildKit fetches the URL.
  let git = ctx.gitContext
  if fileExists(git.tmpWorkTree / ".gitmodules"):
    input.contextErrors.add(newSubjectFinding(
      "", "error", git.context,
      "git submodules of " & git.context & " cannot be checked by build context rules"))
    return false
  if ctx.buildArgIsTrue("BUILDKIT_CONTEXT_KEEP_GIT_DIR"):
    # docker sends .git too (and a moved ref builds a newer commit), which the
    # checkout the rules scanned lacks
    input.contextErrors.add(newSubjectFinding(
      "", "error", git.context,
      "the .git directory of " & git.context &
      " (BUILDKIT_CONTEXT_KEEP_GIT_DIR) cannot be checked by build context rules"))
    return false
  return true

proc addPolicyContexts*(input: var PolicyInput, ctx: DockerInvocation) =
  ## Local directories the build reads, for rules that scan the build context.
  ## Contexts that are not local directories (stdin, URLs, git named contexts)
  ## go to `contextErrors` so those rules cannot pass without checking them.
  var checkedOut = false
  let main =
    if ctx.gitContext != nil:
      if not ctx.gitContext.isCheckedOut():
        discard ctx.gitContext.checkout()
        checkedOut = true
      ctx.gitContext.contextPath()
    else:
      ctx.foundContext.localDir()
  if main != "":
    if not main.dirExists():
      raise newException(ValueError, "build context directory does not exist: " & main)
    # without build context flag support, processGitContext already checked
    # the context out and command-line processing built from it
    if checkedOut and ctx.buildsCheckout(input):
      ctx.newCmdLine = ctx.gitContext.replaceContextArg(ctx.newCmdLine)
    input.contextDirs.add(main)
    input.mainContextDir = main
  elif ctx.foundContext == "-":
    input.contextErrors.add(contextError("the build context from stdin", "-"))
  else:
    input.contextErrors.add(contextError("the build context", ctx.foundContext))
  if ctx.foundExtraContexts != nil:
    for name, value in ctx.foundExtraContexts:
      if value.isImageContext():
        continue
      let dir = value.localDir()
      if dir == "":
        input.contextErrors.add(contextError("the build context " & name, value))
      elif dir notin input.contextDirs:
        input.contextDirs.add(dir)

proc policyDockerfilePath*(ctx: DockerInvocation): string =
  if ctx.dockerFileLoc == stdinIndicator:
    return ""
  if ctx.gitContext != nil:
    let name = if ctx.foundFileArg == "": "Dockerfile" else: ctx.foundFileArg
    return (ctx.gitContext.contextPath() / name).resolvePath()
  if ctx.dockerFileLoc != "":
    return ctx.dockerFileLoc.resolvePath()

proc addPolicyDockerfile*(input: var PolicyInput, ctx: DockerInvocation) =
  input.dockerfilePath = ctx.policyDockerfilePath()
  if ctx.dockerFileLoc == stdinIndicator:
    input.stdinDockerfile = ctx.inDockerFile

proc addCommandInput*(input: var PolicyInput, command: string, pushTargets: seq[string]) =
  input.command     = command
  input.pushTargets = pushTargets

proc evaluateBuildPolicies*(ctx: DockerInvocation) =
  if not policyEnabled():
    return
  let collect = proc(): PolicyInput =
    # push targets are known from the command line even when images are not
    try:
      result = ctx.buildSubjects(allStages = not hasBuildX())
    except CatchableError:
      result = PolicyInput()
      result.errors.add(collectionError("could not collect policy subjects: " &
                                        getCurrentExceptionMsg()))
    result.addPullRefs(ctx)
    result.addCommandInput("build", ctx.buildPushTargets())
    # a copy, so a rule cannot change the host report; push policies run
    # before initCollection(), so only build has host info
    result.host = hostInfo.copy()
  let collectContext = proc(input: var PolicyInput) =
    input.addPolicyContexts(ctx)
    input.addPolicyDockerfile(ctx)
    input.repoPath = repoPathResolver()
  evaluatePolicies(ctx.buildInfo(), collect, ctx.repoResolver(), collectContext)

proc evaluatePushPolicies*(ctx: DockerInvocation, chalk: ChalkObj) =
  if not policyEnabled():
    return
  let build = ctx.pushInfo()
  let collect = proc(): PolicyInput =
    if not ctx.foundAllTags:
      result = pushInput(chalk, ctx.foundImage)
      result.addCommandInput("push", @[ctx.foundImage])
      if chalk != nil and chalk.extract != nil:
        result.pushMarks.add(chalk.extract)
      return
    let tags = repositoryImageTags(ctx.foundImage)
    build["tags"] = pack(tags)
    result.addCommandInput("push", tags)
    for tag in tags:
      try:
        let tagChalk = scanLocalPolicyImage(tag).get(nil)
        let input = pushInput(tagChalk, tag)
        if tagChalk != nil and tagChalk.extract != nil:
          result.pushMarks.add(tagChalk.extract)
        result.subjects.add(input.subjects)
        result.errors.add(input.errors)
      except CatchableError:
        result.errors.add(collectionError("could not inspect image: " & getCurrentExceptionMsg(), tag))
  evaluatePolicies(build, collect, ctx.repoResolver())

proc evaluateFailedPolicies(ctx: DockerInvocation, reason: string) =
  ## The command failed before its policies ran, e.g. on a FROM chalk cannot
  ## evaluate. Report that as a collection error so policy.on_error decides
  ## instead of the failsafe rerunning docker unchecked.
  if not policyEnabled() or policyEvaluated:
    return
  let build =
    case ctx.cmd
    of DockerCmd.build: ctx.buildInfo()
    of DockerCmd.push:  ctx.pushInfo()
    else: return
  let collect = proc(): PolicyInput =
    raise newException(ValueError, reason)
  evaluatePolicies(build, collect, ctx.repoResolver())

template withPolicyOnError*(ctx: DockerInvocation, code: untyped) =
  try:
    code
  except PolicyViolation:
    raise
  except CatchableError:
    let e = getCurrentException()
    ctx.evaluateFailedPolicies(e.msg)
    raise e
