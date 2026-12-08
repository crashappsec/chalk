##
## Copyright (c) 2026, Crash Override, Inc.
##
## This file is part of Chalk
## (see https://crashoverride.com/docs/chalk)
##

## Build and push policy evaluation and mark metadata helpers for Podman.
import std/[
  json,
  options,
  os,
  strutils,
  tables,
]
when defined(posix):
  import std/posix
import ".."/[
  collect,
  policy/configuration,
  policy/engine,
  policy/rules/golden_images,
  policy/summary,
  run_management,
  types,
  utils/exec,
  utils/files,
  utils/tables,
]
import "../docker"/[
  dockerfile,
  ids,
  manifest,
  policy as docker_policy,
  policy_subjects,
  registry,
]
import "./binding"
import "./chalk_platform"
import "./notice"
import "./report"
import "./run"
import "./scan"
import "./types" as podman_types

export engine

proc podmanPolicyEnabled*(): bool =
  ## Safe check that handles unit tests invoked without loaded con4m config.
  if con4mRuntime == nil:
    return false
  return policyEnabled()

proc podmanBuildInfo*(spec: podman_types.PodmanBuildSpec,
                      target: Option[ChalkPlatform],
                      containerfilePath = ""): ChalkDict =
  var platforms: seq[string]
  if target.isSome():
    platforms.add($target.get())
  elif spec.requestedPlatform.isSome():
    platforms.add($spec.requestedPlatform.get())
  let dfPath =
    if containerfilePath != "": containerfilePath
    elif spec.resolvedContainerfile != "": spec.resolvedContainerfile
    else: spec.containerfileArg
  result = ChalkDict()
  result["engine"]          = pack("podman")
  result["command"]         = pack("build")
  result["dockerfile_path"] = pack(dfPath)
  result["context"]         = pack(spec.contextArg)
  result["tags"]            = pack(spec.tags)
  result["platforms"]       = pack(platforms)

proc podmanPushInfo*(route: podman_types.PodmanRoute): ChalkDict =
  let pushTarget = route.destination.get(route.image)
  result = ChalkDict()
  result["engine"]  = pack("podman")
  result["command"] = pack("push")
  result["tags"]    = pack(@[pushTarget])

proc podmanFallbackInfo*(operation: string,
                         args: seq[string] = @[]): ChalkDict =
  result = ChalkDict()
  result["engine"]  = pack("podman")
  result["command"] = pack(operation)
  if operation == "build":
    result["dockerfile_path"] = pack("")
    result["context"]         = pack("")
    result["tags"]            = pack(newSeq[string]())
    result["platforms"]       = pack(newSeq[string]())
  else:
    result["tags"] = pack(newSeq[string]())

proc podmanBuildRepo(contextArg: string): string =
  let dir = contextArg.localDir()
  if dir != "":
    result = gitOriginRepo(dir)
  elif contextArg != "" and contextArg != "-":
    if "://" in contextArg or contextArg.startsWith("git@") or
       contextArg.endsWith(".git"):
      result = normalizeRepo(contextArg)
  if result == "":
    result = repoFromEnv()

proc podmanPushRepo(): string =
  result = gitOriginRepo(getCurrentDir())
  if result == "":
    result = repoFromEnv()

proc podmanBuildRepoResolver(contextArg: string): PolicyRepoResolver =
  return proc(): string = podmanBuildRepo(contextArg)

proc podmanPushRepoResolver(): PolicyRepoResolver =
  return proc(): string = podmanPushRepo()

proc resolvePolicyContainerfile*(spec: podman_types.PodmanBuildSpec): tuple[
    contextDir: string,
    containerfilePath: string,
    text: string,
  ] =
  ## Locate and read the Containerfile for policy evaluation independently of
  ## Podman entrypoint-injection eligibility (supports FROM scratch, heredocs,
  ## escape directives, ARG-in-FROM, cross-platform builds, etc.).
  let contextDir =
    if spec.resolvedContext != "": spec.resolvedContext
    else: spec.contextArg.localDir()
  result.contextDir = contextDir

  if spec.resolvedContainerfile != "" and spec.containerfileText != "":
    result.containerfilePath = spec.resolvedContainerfile
    result.text = spec.containerfileText
    return

  var candidate = ""
  if spec.containerfileArg != "":
    if spec.containerfileArg == "-":
      raise newException(ValueError, "Containerfile from stdin (-f -) cannot be inspected for build policy")
    candidate = spec.containerfileArg.resolvePath()
    if not fileExists(candidate) and contextDir != "":
      let inContext = (contextDir / spec.containerfileArg).resolvePath()
      if fileExists(inContext):
        candidate = inContext
  elif contextDir != "":
    let cf = (contextDir / "Containerfile").resolvePath()
    let df = (contextDir / "Dockerfile").resolvePath()
    if fileExists(cf):
      candidate = cf
    elif fileExists(df):
      candidate = df

  if candidate == "" or not fileExists(candidate):
    raise newException(ValueError, "could not locate Containerfile or Dockerfile for build policy")
  if candidate.endsWith(".in"):
    raise newException(
      ValueError,
      "Containerfile preprocessing (*.in) is not supported for Podman build policy evaluation",
    )

  result.containerfilePath = candidate
  result.text = readFile(candidate)

proc podmanTargetDockerPlatform(spec: podman_types.PodmanBuildSpec,
                                target: Option[ChalkPlatform]): DockerPlatform =
  let selected = spec.selectedBuildPlatform()
  if selected != nil:
    return selected
  if target.isSome():
    return parseDockerPlatform($target.get())
  return getSystemBuildPlatform()

proc effectivePodmanLayers*(spec: podman_types.PodmanBuildSpec): bool =
  ## Effective `--layers` setting for `podman build`. Podman enables layers by
  ## default unless `BUILDAH_LAYERS` or `--layers=false` disables them; when
  ## layers are disabled, Podman ignores `--cache-from` and `--cache-to`.
  if spec.layers.isSome():
    return spec.layers.get()
  let envVal = getEnv("BUILDAH_LAYERS").toLowerAscii()
  if envVal in ["false", "0"]:
    return false
  if envVal in ["true", "1"]:
    return true
  return true

proc resolvePodmanAuthFiles*(authFile = "", dockerConfigDir = ""): seq[string] =
  ## Resolve Podman's registry auth files in containers/image search order:
  ## explicit `--authfile` or `REGISTRY_AUTH_FILE` are exclusive; otherwise
  ## `$XDG_RUNTIME_DIR/containers/auth.json` (or
  ## `/run/containers/<uid>/auth.json` when `XDG_RUNTIME_DIR` is unset on
  ## POSIX), `${XDG_CONFIG_HOME:-$HOME/.config}/containers/auth.json`,
  ## `${DOCKER_CONFIG:-$HOME/.docker}/config.json`, then `$HOME/.dockercfg`.
  ## A nonempty global `--config` overrides DOCKER_CONFIG for this command.
  ## https://github.com/containers/container-libs/blob/image/v5.42.1/image/pkg/docker/config/config.go#L143-L172
  if authFile != "":
    return @[authFile]
  let envAuth = getEnv("REGISTRY_AUTH_FILE")
  if envAuth != "":
    return @[envAuth]
  let runtimeDir = getEnv("XDG_RUNTIME_DIR")
  if runtimeDir != "":
    let runtimeAuth = runtimeDir / "containers" / "auth.json"
    if fileExists(runtimeAuth):
      result.add(runtimeAuth)
  else:
    when defined(posix):
      let uidAuth = "/run/containers/" & $geteuid() & "/auth.json"
      if fileExists(uidAuth):
        result.add(uidAuth)
  let configHome = getEnv("XDG_CONFIG_HOME")
  let configBase =
    if configHome != "": configHome
    else:
      let home = getEnv("HOME")
      if home != "": home / ".config" else: ""
  if configBase != "":
    let configAuth = configBase / "containers" / "auth.json"
    if fileExists(configAuth) and configAuth notin result:
      result.add(configAuth)
  let
    home         = getEnv("HOME")
    dockerConfig = if dockerConfigDir != "": dockerConfigDir else: getEnv("DOCKER_CONFIG")
  var dockerFiles: seq[string]
  if dockerConfig != "":
    dockerFiles.add(dockerConfig / "config.json")
  elif home != "":
    dockerFiles.add(home / ".docker" / "config.json")
  if home != "":
    dockerFiles.add(home / ".dockercfg")
  for path in dockerFiles:
    if fileExists(path) and path notin result:
      result.add(path)

proc resolvePodmanAuthFile*(authFile = ""): string =
  let files = resolvePodmanAuthFiles(authFile)
  if len(files) > 0:
    return files[0]
  return ""

proc newPodmanPolicyInvocation*(spec: podman_types.PodmanBuildSpec,
                                containerfileText: string,
                                containerfilePath = "",
                                target: Option[ChalkPlatform] = none(ChalkPlatform)): DockerInvocation =
  let useLayers = spec.effectivePodmanLayers()
  var buildArgs = spec.buildArgs
  if buildArgs != nil and "TARGETPLATFORM" in buildArgs:
    # Buildah consumes this argument during platform selection. Expansion in
    # the Containerfile uses the resulting built-in TARGETPLATFORM.
    buildArgs = newOrderedTable[string, string]()
    for key, value in spec.buildArgs:
      if key != "TARGETPLATFORM":
        buildArgs[key] = value
  newPolicyBuildInvocation(
    dockerfileText = containerfileText,
    dockerfilePath = containerfilePath,
    contextArg     = spec.contextArg,
    target         = spec.target,
    buildArgs      = buildArgs,
    extraContexts  = spec.extraContexts,
    cacheFrom      = if useLayers: spec.cacheFrom else: @[],
    cacheTo        = if useLayers: spec.cacheTo else: @[],
    tags           = spec.tags,
    targetPlatform = podmanTargetDockerPlatform(spec, target),
  )

proc buildDigestPolicies(): Table[string, seq[AllowedImage]] =
  if con4mRuntime == nil:
    return
  try:
    for policy in policyConfigs():
      if not policy.isEvaluated():
        continue
      selectPolicy(policy)
      try:
        let settings = loadGoldenImagesConfig()
        if settings.isNone():
          continue
        let allowed = settings.get().allowed
        for entry in allowed:
          if entry.kind == "digest":
            result[policy.id] = allowed
            break
      except CatchableError:
        # The policy engine reports invalid settings under policy.on_error.
        discard
  finally:
    selectPolicy(PolicyConfig())

proc setRequiredPolicyBindings(spec: var podman_types.PodmanBuildSpec, ctx: DockerInvocation,
                               resolvedBases: Table[int, string],
                               policies: Table[string, seq[AllowedImage]]) =
  if ctx == nil or policyOutcome == nil or policyOutcome.mode != "enforce":
    return
  for evaluated in policyOutcome.policies:
    if evaluated.effectiveMode != "enforce" or "golden_images" notin evaluated.rules:
      continue
    if evaluated.id notin policies:
      continue
    let allowed = policies[evaluated.id]
    for idx, reference in resolvedBases:
      let image = ctx.dfSections[idx].foundImage
      let digests = @[ctx.dfSections[idx].image.digest] & ctx.dfSections[idx].altDigests
      try:
        # A matching glob approves the original name independently of its digest.
        if image.checkImage(@[], allowed).result == mrAllowed or
            image.checkImage(digests, allowed).result != mrAllowed:
          continue
      except CatchableError:
        # If a matcher failed, retain the evaluated identity.
        discard
      spec.requiredPolicyBases[idx] = reference

var policyCancellation = none(podman_types.ChildResult)

proc podmanPolicyCancellation*(): Option[podman_types.ChildResult] =
  ## A Podman child of the last build policy evaluation was interrupted
  ## (Ctrl-C/SIGTERM), so the build must not be launched.
  return policyCancellation

proc noteCancellation(child: podman_types.ChildResult): bool =
  if child.isCancellation():
    if policyCancellation.isNone():
      policyCancellation = some(child)
    return true
  return false

proc localImagePlatform(exe: string, info: JsonNode,
                        requested: DockerPlatform): DockerPlatform =
  let inspected = DockerPlatform(os: info{"Os"}.getStr().toLowerAscii(),
                                 architecture: info{"Architecture"}.getStr().toLowerAscii(),
                                 variant: info{"Variant"}.getStr().toLowerAscii())
  if not inspected.isKnown() or not requested.isKnown():
    return inspected
  let platform = requested.normalize()
  let local = inspected.normalize()
  if inspected.variant != "" or local.os != platform.os or
      local.architecture != platform.architecture or
      (local.architecture != "arm" and platform.variant == ""):
    return local

  # Podman inspect omits the OCI variant. Have libimage match the local
  # configuration and confirm it selected the same image we inspected.
  let imageId = info{"Id"}.getStr()
  let tags = info{"RepoTags"}
  if validConfigId(imageId) and tags != nil and tags.kind == JArray:
    for tag in tags:
      if tag.kind != JString or tag.getStr() == "":
        continue
      # RepoTags contains the store's fully qualified names, even if FROM
      # used a short name. The explicit transport keeps this a registry
      # reference, and --policy never confines lookup to the local store.
      let proof = runCaptured(exe, @["pull", "--quiet", "--policy", "never",
                                     "--platform", $platform, "docker://" & tag.getStr()])
      if proof.child.kind == podman_types.ceExited and proof.child.exitCode == 0 and
          proof.stdout.strip() == imageId:
        return platform
      if noteCancellation(proof.child):
        break
  return nil

proc inspectLocalPodmanRepoDigests(exe: string, image: DockerImage,
                                   requested: DockerPlatform): tuple[
    present: bool,
    imageId: string,
    digests: seq[DockerImage],
    platform: DockerPlatform,
  ] =
  if exe == "":
    return (false, "", @[], nil)
  let inspected = runCaptured(exe, @["image", "inspect", image.asRepoRef(), "--format", "json"])
  if noteCancellation(inspected.child) or
      inspected.child.kind != podman_types.ceExited or inspected.child.exitCode != 0:
    return (false, "", @[], nil)
  try:
    let arr = parseJson(inspected.stdout)
    if arr.kind != JArray or arr.len == 0 or arr[0].kind != JObject:
      return (false, "", @[], nil)
    let verifiedPlatform = localImagePlatform(exe, arr[0], requested)
    let repoDigestsNode = arr[0]{"RepoDigests"}
    var rawDigests: seq[string]
    if repoDigestsNode != nil and repoDigestsNode.kind == JArray:
      for entry in repoDigestsNode:
        if entry.kind == JString:
          rawDigests.add(entry.getStr())
    return (true, arr[0]{"Id"}.getStr(), parseImages(rawDigests, defaultTag = image.tag), verifiedPlatform)
  except CatchableError:
    return (false, "", @[], nil)

proc selectLocalDigests(image: DockerImage, localDigests: seq[DockerImage]): seq[string] =
  ## Every RepoDigest of the best-matching repository. An image pulled through
  ## a manifest list lists both the list and the platform manifest digests, and
  ## a golden_images digest rule may name either.
  var sameRepo, sameRegistry, other: seq[DockerImage]
  let repo = image.canonicalRepository()
  for remote in localDigests:
    if remote.digest == "":
      continue
    if remote.canonicalRepository() == repo:
      sameRepo.add(remote)
    elif remote.registry == image.registry:
      sameRegistry.add(remote)
    else:
      other.add(remote)
  for bucket in [sameRepo, sameRegistry, other]:
    if len(bucket) == 0:
      continue
    let chosen = bucket[0].canonicalRepository()
    for remote in bucket:
      if remote.canonicalRepository() == chosen and remote.digest notin result:
        result.add(remote.digest)
    return

proc pinPodmanBuildSectionBaseImages*(ctx: DockerInvocation,
                                     spec: var podman_types.PodmanBuildSpec,
                                     exe = "",
                                     allStages = false,
                                     canInspectLocalStore = true): Table[int, string] {.discardable.} =
  if len(ctx.platforms) == 0:
    return
  let builtSections = ctx.builtDockerSections(allStages)
  if len(builtSections) == 0:
    return
  let
    rootSection = ctx.getBaseDockerSection()
    # Buildah counts every stage through --target, including unused stages.
    buildSelectsPlatform = ctx.getTargetDockerSection() != ctx.dfSections[0] or
                           spec.selectedBuildPlatform() != nil
  withRegistryAccess(newAuthFilesRegistryAccess(resolvePodmanAuthFiles(spec.authfile, spec.dockerConfig))):
    for idx, s in ctx.dfSections:
      if policyCancellation.isSome():
        break
      if s notin builtSections:
        continue
      let base = ctx.getBaseDockerSection(s)
      if s != base:
        continue
      if s.image.repo == "scratch":
        continue
      if ctx.stageContext(s).isSome():
        continue
      if s.image.isPinned():
        continue
      let stagePlatforms = s.platformsOrDefault(ctx.platforms)
      # libimage upgrades missing to newer when Buildah supplies a platform.
      # https://github.com/containers/buildah/blob/v1.45.2/vendor/go.podman.io/common/libimage/pull.go#L504-L515
      let useLocalCache =
        spec.pullPolicy == podman_types.bppNever or
        (spec.pullPolicy == podman_types.bppMissing and not buildSelectsPlatform and s.platform == nil)
      var resolvedDigest = ""
      var altDigests: seq[string]
      var localImageId = ""
      var skipRemoteFallback = false
      if useLocalCache:
        if not canInspectLocalStore:
          # Alternate Podman store or remote connection (`--root`, `--runroot`,
          # `--connection`, `--url`, `--remote`, `--imagestore`,
          # `--storage-driver`, `--storage-opt`, `--transient-store`): do not
          # inspect the default local store or substitute a remote digest that
          # may differ from the target store's cached tag.
          skipRemoteFallback = true
        elif exe != "":
          let requested = if len(stagePlatforms) == 1: stagePlatforms[0] else: nil
          let stagePlatKnown = requested.isKnown()
          let local = inspectLocalPodmanRepoDigests(exe, s.image, requested)
          if policyCancellation.isSome():
            break
          let platformMatches =
            local.present and
            stagePlatKnown and
            local.platform.isKnown() and
            local.platform == stagePlatforms[0]
          if platformMatches:
            let digests = selectLocalDigests(s.image, local.digests)
            if len(digests) > 0:
              resolvedDigest = digests[0]
              altDigests = digests[1 .. ^1]
            localImageId = local.imageId
            # With --pull=never, or --pull=missing without an explicit platform,
            # Podman builds from its local cached image when present for the
            # stage's effective platform; do not substitute a different remote tag.
            skipRemoteFallback = true
          elif spec.pullPolicy == podman_types.bppNever:
            skipRemoteFallback = true
          elif local.present and (not local.platform.isKnown() or not stagePlatKnown):
            # Local image exists, but its platform or the stage's effective
            # platform could not be established; leave the digest unknown.
            skipRemoteFallback = true
      if resolvedDigest == "" and not skipRemoteFallback:
        try:
          let fetched = fetchListOrImageManifest(s.image, stagePlatforms)
          resolvedDigest = fetched.asImage().digest
        except CatchableError:
          trace("podman policy: could not pin " & $s.image & " due to: " &
                getCurrentExceptionMsg())
      if resolvedDigest != "":
        s.image.digest = resolvedDigest
        s.altDigests = altDigests
        spec.pinnedBaseDigests[stageDictKey(ctx.dfSections, idx)] = @[resolvedDigest] & altDigests
        result[idx] = if validConfigId(localImageId): localImageId else: s.image.asRepoDigest()
        if s == rootSection:
          spec.policyRootImage = result[idx]

proc addPodmanSbomScannerRef*(input: var PolicyInput,
                              spec: podman_types.PodmanBuildSpec) =
  if spec.sbom.scannerImage == "":
    if spec.sbom.preset != "":
      # Native `--sbom=<preset>` selects a scanner image from host Buildah
      # configuration at runtime; record a pullRefError so `policy.registries`
      # pull rules evaluate it under `policy.on_error` rather than passing silently.
      input.pullRefErrors.add(collectionError(
        "cannot determine scanner image for --sbom=" & spec.sbom.preset &
        " without --sbom-scanner-image",
      ))
    return
  let img = parseImage(spec.sbom.scannerImage, defaultTag = "")
  var digests: seq[string]
  if img.digest != "":
    digests.add(img.digest)
  input.pullRefs.add(PolicySubject(
    image:   img,
    raw:     spec.sbom.scannerImage,
    digests: digests,
    source:  "sbom_scanner",
  ))

proc populatePodmanMarkPolicyMetadata*(spec: podman_types.PodmanBuildSpec,
                                       baseChalk: ChalkObj,
                                       dict: ChalkDict,
                                       target: Option[ChalkPlatform] = none(ChalkPlatform)) =
  ## Populate DOCKER_BASE_IMAGES, DOCKER_COPY_IMAGES, and
  ## DOCKER_ADDITIONAL_CONTEXTS into `dict` using the shared Docker formatters
  ## so `podman push` (and cross-engine `docker push`) can evaluate policy rules.
  if spec.extraContexts != nil and len(spec.extraContexts) > 0:
    let sanitizedContexts = newOrderedTable[string, string]()
    for k, v in spec.extraContexts:
      sanitizedContexts[k] = sanitizeContextRef(v)
    dict.setIfNeeded("DOCKER_ADDITIONAL_CONTEXTS", sanitizedContexts)
  if spec.containerfileText == "":
    return
  let ctx = newPodmanPolicyInvocation(
    spec,
    spec.containerfileText,
    spec.resolvedContainerfile,
    target,
  )
  if spec.pinnedBaseDigests.len > 0:
    for idx, s in ctx.dfSections:
      if s.image.digest == "":
        let key = stageDictKey(ctx.dfSections, idx)
        let digests = spec.pinnedBaseDigests.getOrDefault(key)
        if digests.len > 0:
          s.image.digest = digests[0]
          s.altDigests = digests[1 .. ^1]
  let targetSection = ctx.getTargetDockerSection()
  if targetSection != nil:
    let baseSection = ctx.getBaseDockerSection(targetSection)
    if baseSection != nil:
      if baseSection.image.digest == "" and spec.startupPlan.isSome():
        let b = spec.startupPlan.get().binding
        if b.kind == bbRegistryDigest:
          let pinned = parseImage(b.reference, defaultTag = "")
          if pinned.digest != "":
            baseSection.image.digest = pinned.digest
      if baseChalk != nil:
        if "_IMAGE_CONFIG_DIGEST" notin baseChalk.collectedData:
          let digest = baseChalk.imageId.extractDockerHash()
          if digest != "":
            baseChalk.collectedData["_IMAGE_CONFIG_DIGEST"] = pack(digest)
        if "_METADATA_ID" notin baseChalk.collectedData and
           baseChalk.extract != nil and "METADATA_ID" in baseChalk.extract:
          baseChalk.collectedData["_METADATA_ID"] = baseChalk.extract["METADATA_ID"]
        baseSection.chalk = baseChalk
  let allStages = not spec.skipUnusedStages.get(true)
  dict.setIfNeeded("DOCKER_BASE_IMAGES", ctx.formatBaseImages(allStages = allStages))
  let copyImages = ctx.formatCopyImages()
  if len(copyImages) > 0:
    dict.setIfNeeded("DOCKER_COPY_IMAGES", copyImages)

proc addPodmanPolicyContexts*(input: var PolicyInput,
                              spec: podman_types.PodmanBuildSpec,
                              contextDir: string) =
  if contextDir != "" and dirExists(contextDir):
    input.contextDirs.add(contextDir)
    input.mainContextDir = contextDir
  elif spec.contextArg == "-":
    input.contextErrors.add(contextError("the build context from stdin", "-"))
  else:
    input.contextErrors.add(contextError("the build context", sanitizeContextRef(spec.contextArg)))
  if spec.extraContexts != nil:
    for name, value in spec.extraContexts:
      if value.isImageContext():
        continue
      let dir = value.localDir()
      if dir == "":
        input.contextErrors.add(contextError("the build context " & name, sanitizeContextRef(value)))
      elif dir notin input.contextDirs:
        input.contextDirs.add(dir)

proc evaluatePodmanBuildPolicies*(spec: var podman_types.PodmanBuildSpec,
                                  target: Option[ChalkPlatform] = none(ChalkPlatform),
                                  exe = "",
                                  initErr = "",
                                  canInspectLocalStore = true) =
  if not podmanPolicyEnabled():
    return
  policyCancellation = none(podman_types.ChildResult)
  let allStages = not spec.skipUnusedStages.get(true)
  var
    resolvedContextDir = spec.resolvedContext
    resolvedDfPath     = spec.resolvedContainerfile
    resolvedDfText     = spec.containerfileText
    resolveErr         = ""
  try:
    let resolved = resolvePolicyContainerfile(spec)
    resolvedContextDir = resolved.contextDir
    resolvedDfPath     = resolved.containerfilePath
    resolvedDfText     = resolved.text
  except CatchableError:
    resolveErr = getCurrentExceptionMsg()
    if resolvedContextDir == "":
      resolvedContextDir = spec.contextArg.localDir()

  let build = podmanBuildInfo(spec, target, resolvedDfPath)
  let digestPolicies = buildDigestPolicies()
  var capturedSpec = spec
  var policyCtx: DockerInvocation
  var resolvedBases: Table[int, string]
  let collect = proc(): PolicyInput =
    if resolveErr != "":
      raise newException(ValueError, resolveErr)
    let ctx = newPodmanPolicyInvocation(capturedSpec, resolvedDfText, resolvedDfPath, target)
    if digestPolicies.len > 0:
      resolvedBases = ctx.pinPodmanBuildSectionBaseImages(
        capturedSpec, exe, allStages = allStages, canInspectLocalStore = canInspectLocalStore)
      policyCtx = ctx
    result = ctx.buildSubjects(allStages = allStages)
    if initErr != "":
      # Keep evaluating image and registry subjects even when host collection
      # initialization failed, while still surfacing the error for on_error=block.
      result.errors.add(collectionError(initErr))
    result.addPullRefs(ctx, includeSyntax = false)
    result.addPodmanSbomScannerRef(capturedSpec)
    result.addCommandInput("build", ctx.buildPushTargets())
    result.preferContainerignore = true
    result.host = hostInfo.copy()

  let collectContext = proc(input: var PolicyInput) =
    input.addPodmanPolicyContexts(capturedSpec, resolvedContextDir)
    input.dockerfilePath = resolvedDfPath
    input.preferContainerignore = true
    input.repoPath = repoPathResolver()

  try:
    evaluatePolicies(build, collect, podmanBuildRepoResolver(spec.contextArg), collectContext)
  finally:
    spec.pinnedBaseDigests = capturedSpec.pinnedBaseDigests
    spec.policyRootImage = capturedSpec.policyRootImage
  spec.setRequiredPolicyBindings(policyCtx, resolvedBases, digestPolicies)
  if spec.requiredPolicyBases.len > 0:
    # Stage indices must refer to the same Containerfile the policy evaluated.
    spec.containerfileText = resolvedDfText

proc normalizePodmanPushTargets*(route: podman_types.PodmanRoute): seq[string] =
  let rawTarget = route.destination.get(route.image)
  let regTarget = registryPushReference(rawTarget)
  if regTarget != "":
    result.add(regTarget)

proc evaluatePodmanPushPolicies*(route: podman_types.PodmanRoute, chalk: ChalkObj) =
  if not podmanPolicyEnabled():
    return
  let pushTargets = normalizePodmanPushTargets(route)
  let build = podmanPushInfo(route)
  let collect = proc(): PolicyInput =
    result = pushInput(chalk, route.image)
    result.addCommandInput("push", pushTargets)
    result.preferContainerignore = true
    if chalk != nil and chalk.extract != nil:
      result.pushMarks.add(chalk.extract)
  evaluatePolicies(build, collect, podmanPushRepoResolver())

proc evaluateFailedPodmanPolicies*(operation, reason: string,
                                   info: ChalkDict,
                                   contextArg = "") =
  ## Called when a build or push cannot be parsed or prepared before its
  ## policies run. Reports the failure as a collection error so
  ## `policy.on_error` decides instead of silently bypassing enforcement.
  if not podmanPolicyEnabled() or policyEvaluated:
    return
  let collect = proc(): PolicyInput =
    raise newException(ValueError, reason)
  let resolver =
    if operation == "push": podmanPushRepoResolver()
    else: podmanBuildRepoResolver(contextArg)
  evaluatePolicies(info, collect, resolver)

proc skipReasonMessage*(skip: PodmanSkip): string =
  case skip.reason.kind
  of psrUnsupportedFlag:
    if skip.reason.flag.isSome():
      return "unsupported podman flag: " & string(skip.reason.flag.get())
    return "unsupported podman flag"
  of psrInvalidFlag:
    if skip.reason.flag.isSome():
      return "invalid or unsupported podman flag value: " & string(skip.reason.flag.get())
    return "invalid podman flag value"
  of psrUnsupportedCommandForm:
    return "unsupported podman command form"
  of psrOperandUnavailable:
    return "podman build context operand is missing or ambiguous"
  of psrNonLocalContext:
    return "non-local podman build context cannot be inspected"
  of psrImageScanUnavailable:
    return "could not inspect local podman image before push"
  of psrUnsupportedReference:
    return "unsupported podman image reference"
  else:
    return "podman command cannot be evaluated for policy: " & $skip.reason.kind

proc flushPodmanPolicyBeforePassThrough*(reportArgs: seq[string],
                                         confidentialArgs: seq[podman_types.PodmanConfidentialArg],
                                         quietOutput = false) =
  ## Emit policy reporting and GITHUB_STEP_SUMMARY before `execReplacingSelf`
  ## hands off to native `podman` (for observe-mode or passing uninstrumentable
  ## builds), since `execve` never returns to Chalk.
  if policyOutcome == nil:
    return
  try:
    if "_POLICY_RESULTS" notin subscribedKeys:
      initCollection(collectHost = false)
    doPodmanPolicyOnlyReporting(reportArgs, confidentialArgs, quietOutput)
  except CatchableError:
    error("podman policy: reporting before passthrough failed: " &
          getCurrentExceptionMsg())
  try:
    writePolicySummary()
  except CatchableError:
    warn("policy: could not write the GitHub step summary: " &
         getCurrentExceptionMsg())

proc podmanPolicyBlocked*(reportArgs: seq[string],
                          confidentialArgs: seq[podman_types.PodmanConfidentialArg],
                          quietOutput = false,
                          msg = "") {.noreturn.} =
  ## Stop a build or push refused by build policy without running native podman.
  let reason = if msg != "": msg else: getCurrentExceptionMsg()
  if reason != "":
    error(reason)
  setExitCode(1)
  try:
    if "_POLICY_RESULTS" notin subscribedKeys:
      initCollection(collectHost = false)
    doPodmanReporting(reportArgs, confidentialArgs, "fail", quietOutput)
  except CatchableError:
    error("podman policy: reporting failed: " & getCurrentExceptionMsg())
  try:
    writePolicySummary()
  except CatchableError:
    warn("policy: could not write the GitHub step summary: " &
         getCurrentExceptionMsg())
  quitChalkWithStatus(1)
