##
## Copyright (c) 2023-2024, Crash Override, Inc.
##
## This file is part of Chalk
## (see https://crashoverride.com/docs/chalk)
##

## This plugin uses information from the config file to set metadata
## keys.

import std/[
  algorithm,
  os,
  sequtils,
  uri,
]
import ".."/[
  chalkjson,
  config,
  plugin_api,
  podman/env,
  run_management,
  types,
  utils/envvars,
  utils/files,
  utils/sets,
  utils/times,
]
import "."/[
  vctlGit,
]

type AlreadyRanError = object of CatchableError

var alreadyRan = initHashSet[string]()

proc clearCallback(self: Plugin) {.cdecl.} =
  alreadyRan = initHashSet[string]()

proc ensureRunCallback[T](cb: CallbackObj, args: seq[Box]): T =
  let value = runCallback(cb, args)
  if value.isNone():
    raise newException(ValueError, "missing implementation of " & $(cb))
  return unpack[T](value.get())

proc timeoutExe(): string =
  let found = findAllExePaths("timeout")
  if len(found) == 0:
    raise newException(ValueError, "the timeout command, needed to bound the run, was not found")
  return found[0]

proc withDeadline*(cmd: string, seconds: int, timeout = timeoutExe()): string =
  ## `cmd` stopped after `seconds` by `timeout`. Through `sh -c`, as tool
  ## commands may start with variable assignments (semgrep's `PATH=`).
  timeout & " -s TERM " & $seconds & " /bin/sh -c " & quoteShell(cmd)

proc prepareToolCommand*(exe, argv: string, deadline = 0, timeout = ""): tuple[
    cmd: string,
    usesPodman: bool,
  ] =
  ## Build a tool shell command and detect Podman before `withDeadline` wraps
  ## and re-escapes the command for `/bin/sh -c`.
  let rawCmd = exe & " " & argv.strip()
  result.usesPodman = commandUsesPodman(rawCmd)
  if deadline > 0:
    let resolvedTimeout = if timeout != "": timeout else: timeoutExe()
    result.cmd = rawCmd.withDeadline(deadline, resolvedTimeout)
  else:
    result.cmd = rawCmd

proc runTool*(tool: string, path: string, force = false, record = true,
              deadline = 0): ChalkDict =
  ## `force` runs `tool` even if it already ran on `path`; without `record`
  ## the run does not count as one, so chalk's own run can still follow.
  ## With `deadline`, the scan is stopped after that many seconds whatever
  ## the tool's own timeout setting; raises `ValueError` up front when the
  ## `timeout` command is missing.
  let key = tool & ":" & path
  if not force and key in alreadyRan:
    raise newException(AlreadyRanError, "")
  let timeout = if deadline > 0: timeoutExe() else: ""
  # Record an attempt before discovery and execution. Once recorded, failures
  # and empty results also suppress ordinary reruns for this tool and path.
  if record:
    alreadyRan.incl(key)

  trace("Running tool: " & tool & " - " & path)
  result = ChalkDict()
  let args = @[pack(path)]
  let base = "tool." & tool
  var exe  = ensureRunCallback[string](attrGet[CallbackObj](base & ".get_tool_location"), args)

  if exe == "":
    let installed = ensureRunCallback[bool](attrGet[CallbackObj](base & ".attempt_install"), args)
    if not installed:
      trace(tool & ": could not be installed. skipping")
      return
    exe = ensureRunCallback[string](attrGet[CallbackObj](base & ".get_tool_location"), args)

  if exe == "":
    trace(tool & ": could not be found. skipping")
    return

  let argv = ensureRunCallback[string](attrGet[CallbackObj](base & ".get_command_args"), args)
  let prepared = prepareToolCommand(exe, argv, deadline, timeout)
  trace(prepared.cmd)
  var outs: seq[Box]
  withPodmanSanitizedEnv(prepared.usesPodman):
    outs = unpack[seq[Box]](c4mSystem(@[pack(prepared.cmd)]).get())

  let d = ensureRunCallback[ChalkDict](attrGet[CallbackObj](base & ".produce_keys"), outs)
  if len(d) == 0:
    trace(tool & ": produced no keys. skipping")
    return
  if d.contains("error"):
    error(tool & ": " & unpack[string](d["error"]))
    return
  if d.contains("warn"):
    warn(tool & ": " & unpack[string](d["warn"]))
    d.del("warn")
  if d.contains("info"):
    info(tool & ": " & unpack[string](d["info"]))
    d.del("info")

  trace(tool & ": produced keys " & $(d.keys().toSeq()))
  return d

proc runOneTool(tool: string, path: string): ChalkDict =
  # Reuse tool output within a GitHub Actions job through RUNNER_TEMP.
  # The key contains only the tool name and scan path. Changes to files,
  # configuration, or scanner versions do not invalidate an existing entry.
  # This cache is separate from the container engine's layer cache.
  # See: https://docs.github.com/en/actions/reference/workflows-and-actions/variables
  let
    CI          = getEnv("CI")
    RUNNER_TEMP = getEnv("RUNNER_TEMP")
    key         = tool & "-" & path.encodeUrl()
    tmp         = RUNNER_TEMP.joinPath(key)

  result = ChalkDict()
  if CI == "" or RUNNER_TEMP == "":
    return runTool(tool, path)
  else:
    try:
      trace(tool & ": acquiring exlusive tmp file " & tmp)
      discard acquireExclusiveFile(tmp)
      result = runTool(tool, path)
      discard tryToWriteFile(tmp, result.toJson())
    except AlreadyExists:
      # another build already ran external tool
      let content = tryToLoadFile(tmp)
      if content == "":
        warn(
          tool & ": exlusive tmp file is empty. " &
          "Possible due to race condition as another " &
          "parallel chalk process didnt write it yet"
        )
        raise newException(AlreadyRanError, "")
      else:
        try:
          trace(tool & ": reading cached output from exlusive tmp file " & tmp)
          result = content.extractOneChalkJson(tmp)
        except:
          error(tool & ": could not parse output from exclusive tmp file due to: " & getCurrentExceptionMsg())
          raise newException(AlreadyRanError, "")
    except:
      error(tool & ": could not aquire exclusive tmp file due to " & getCurrentExceptionMsg())
      return runTool(tool, path)

proc toolBase(path: string): ChalkDict =
  let resolved = path.resolvePath()
  result = ChalkDict()

  var
    toolInfo = initTable[string, seq[(int, string)]]()
  let
    runSBOM    = attrGet[bool]("run_sbom_tools")
    runSAST    = attrGet[bool]("run_sast_tools")
    runSecrets = attrGet[bool]("run_secret_scanner_tools")

  # tools should only run during insert operations
  # note this is a subset of chalkable operations
  if getBaseCommandName() notin @["build", "insert"]:
    return result

  for k in getChalkSubsections("tool"):
    let v = "tool." & k
    if not attrGet[bool](v & ".enabled"): continue
    let kind = attrGet[string](v & ".kind")
    if not runSBOM    and kind == "sbom":           continue
    if not runSAST    and kind == "sast":           continue
    if not runSecrets and kind == "secret_scanner": continue

    let tool = (attrGet[int](v & ".priority"), k)
    if kind notin toolInfo:
      toolInfo[kind] = @[tool]
    else:
      toolInfo[kind].add(tool)

  for k, v in toolInfo:
    for (ignore, tool) in v.sorted():
      try:
        withDuration():
          let data = tool.runOneTool(resolved)
        # merge multiple tools into a single structure
        # for example first tool returns:
        # { SBOM: { foo: {...} } }
        # and second tool returns:
        # { SBOM: { bar: {...} } }
        # merged structure should be:
        # { SBOM: { foo: {...}, bar: {...} } }
        result.merge(data.nestWith(tool))
        let timing = ChalkDict()
        timing["EXTERNAL_TOOL_DURATION"] = pack(duration.inMilliseconds())
        # add duration with structure:
        # { 'EXTERNAL_TOOL_DURATION': {'<tool>': {'<path>': duration_ms}}}
        result.merge(timing.nestWith(resolved).nestWith(tool), deep = true)
        if len(data) >= 0 and attrGet[bool]("tool." & tool & ".stop_on_success"):
          break
      except AlreadyRanError:
        trace(tool & ": already ran for " & resolved & ". skipping")
      except:
        error(tool & ": " & getCurrentExceptionMsg())

proc getToolPath(path: string): string =
  # Context scans prefer the containing repository root, which can include
  # files outside a narrower build context. For SBOM tools, this is source
  # inventory. Image inventory is collected separately as _IMAGE_SBOM.
  let
    git = getPluginByName("vctl_git")
  try:
    return git.getRepoFor(path)
  except KeyError:
    return path

proc toolGetChalkTimeHostInfo(self: Plugin): ChalkDict {.cdecl.} =
  result = ChalkDict()
  for c in getContextDirectories():
    result.merge(toolBase(getToolPath(c)))
    # only care about first context
    break

proc toolGetChalkTimeArtifactInfo(self: Plugin, obj: ChalkObj):
                                 ChalkDict {.cdecl.} =
  result = ChalkDict()
  if obj.fsRef != "":
    result.merge(toolBase(obj.fsRef))
  elif getBaseCommandName() == "build":
    for c in getContextDirectories():
      result.merge(toolBase(getToolPath(c)))
      # only care about first context
      break
  else:
    result.merge(toolBase(obj.name))

proc loadExternalTool*() =
  newPlugin("tool",
            clearCallback  = PluginClearCb(clearCallback),
            ctHostCallback = ChalkTimeHostCb(toolGetChalkTimeHostInfo),
            ctArtCallback  = ChalkTimeArtifactCb(toolGetChalkTimeArtifactInfo))
