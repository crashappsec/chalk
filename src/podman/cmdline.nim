##
## Copyright (c) 2026, Crash Override, Inc.
##
## This file is part of Chalk
## (see https://crashoverride.com/docs/chalk)
##

import std/[
  options,
  os,
  strutils,
  tables,
]
import "../docker"/dockerfile
import "./notice"
import "./report"
import "./chalk_platform"
import "./types"

type NoticeTarget = object
  operation:        PodmanOperation
  leadingFlag:      Option[SafeFlagName]
  unknownFlag:      Option[SafeFlagName]
  argStart:         int
  canLocalPushScan: bool
  isFarm:           bool
  dockerConfig:     string

const
  podmanGlobalBooleanFlags = [
    "-r",
    "--remote",
    "--noout",
    "--syslog",
    "--trace",
    "--transient-store",
  ]
  podmanGlobalValueFlags = [
    "--cdi-spec-dir",
    "--cgroup-manager",
    "--cni-config-dir",
    "--config",
    "--conmon",
    "--connection",
    "--cpu-profile",
    "--db-backend",
    "--events-backend",
    "--hooks-dir",
    "--identity",
    "--imagestore",
    "--log-level",
    "--memory-profile",
    "--module",
    "--network-cmd-path",
    "--network-config-dir",
    "--out",
    "--root",
    "--rootless-cni-sync-timeout",
    "--runroot",
    "--runtime",
    "--runtime-flag",
    "--seccomp-policy",
    "--ssh",
    "--storage-driver",
    "--storage-opt",
    "--tls-ca",
    "--tls-cert",
    "--tls-details",
    "--tls-key",
    "--tmpdir",
    "--url",
    "--volumepath",
  ]
  # Root flags recognized for routing even though policy cannot model their effects.
  # Podman v5.7.1 cmd/podman/root.go defines their arity, including -H.
  podmanHiddenValueFlags = [
    "--context", "--default-mounts-file", "--host", "-H", "--max-workers",
    "--namespace", "--network-backend", "--pull-option", "--registries-conf",
  ]
  podmanHiddenBooleanFlags = ["-D", "--debug"]
  # `--module` loads a containers.conf(5) module, which may set
  # `[engine] remote` or storage options.
  podmanStoreOrRemoteFlags = [
    "-r",
    "--remote",
    "--transient-store",
    "-c",
    "--connection",
    "--module",
    "--url",
    "--root",
    "--runroot",
    "--imagestore",
    "--storage-driver",
    "--storage-opt",
  ]

  # https://github.com/containers/podman/blob/v5.7.1/docs/source/markdown/podman.1.md#commands
  podmanCommandNames = [
    "artifact", "attach", "auto-update", "build", "buildx", "commit",
    "completion", "compose", "container", "cp", "create", "diff", "events",
    "exec", "export", "farm", "generate", "healthcheck", "help", "history",
    "image", "images", "import", "info", "init", "inspect", "kill", "kube",
    "load", "login", "logout", "logs", "machine", "manifest", "mount",
    "network", "pause", "pod", "port", "ps", "pull", "push", "quadlet",
    "rename", "restart", "rm", "rmi", "run", "save", "search", "secret",
    "start", "stats", "stop", "system", "tag", "top", "umount", "unmount",
    "unpause", "unshare", "untag", "update", "version", "volume", "wait",
  ]

proc isExplicitTrueBool(value: string): bool =
  value in ["1", "t", "T", "true", "TRUE", "True"]

proc isExplicitFalseBool(value: string): bool =
  value in ["0", "f", "F", "false", "FALSE", "False"]

proc isTrueBoolFlag(cur, flag: string): bool =
  if cur == flag:
    return true
  let prefix = flag & "="
  if cur.startsWith(prefix):
    return not isExplicitFalseBool(cur[len(prefix) .. ^1])
  return false

proc isFalseHelpOrVersionFlag(cur: string): bool =
  for flag in ["-h", "--help", "-v", "--version"]:
    let prefix = flag & "="
    if cur.startsWith(prefix) and isExplicitFalseBool(cur[len(prefix) .. ^1]):
      return true
  return false

proc isFalseHelpFlag(cur: string): bool =
  for flag in ["-h", "--help"]:
    let prefix = flag & "="
    if cur.startsWith(prefix) and isExplicitFalseBool(cur[len(prefix) .. ^1]):
      return true
  return false

proc commandHelp(args: seq[string], start: int,
                 operation: PodmanOperation, leadingHelp: bool): bool

proc rememberLeadingFlag(target: var Option[SafeFlagName], raw: string) =
  if target.isNone():
    target = safeFlagName(raw)

proc isStoreOrRemoteFlag(cur: string): bool =
  for flag in ["-r", "--remote", "--transient-store"]:
    if cur == flag or cur.startsWith(flag & "="):
      return isTrueBoolFlag(cur, flag)
  for flag in podmanStoreOrRemoteFlags:
    if flag in ["-r", "--remote", "--transient-store"]:
      continue
    if cur == flag or cur.startsWith(flag & "=") or
       (flag == "-c" and cur.startsWith("-c") and len(cur) > 2):
      return true
  return false

proc splitRootCluster(flag: string): seq[string] =
  ## A short value flag consumes the rest of the token, including any 'h'.
  if flag.len < 3 or flag[1] notin {'D', 'h', 'r', 'v'} or flag[2] == '=':
    return
  var i = 1
  while i < flag.len:
    if flag[i] notin {'D', 'h', 'r', 'v', 'H', 'c'}:
      return @[]
    if flag[i] in {'H', 'c'} or
        (i < flag.high and flag[i + 1] == '='):
      result.add("-" & flag[i .. ^1])
      break
    result.add("-" & $flag[i])
    inc i

proc skipGlobalFlags(args: var seq[string], i: var int,
                     leadingFlag: var Option[SafeFlagName],
                     canLocalPushScan, leadingHelp: var bool, dockerConfig: var string,
                     policyGlobals: bool): bool =
  ## Consume documented Podman global/persistent flags starting at `args[i]`.
  ## Stop at version requests, `--`, unknown flags or missing operands.
  while i < len(args) and args[i].startsWith("-") and args[i] != "-":
    if policyGlobals:
      let cluster = splitRootCluster(args[i])
      if cluster.len > 1:
        args[i .. i] = cluster
    let cur = args[i]
    if cur == "-h" or cur.startsWith("-h=") or cur == "--help" or cur.startsWith("--help="):
      leadingHelp = not isFalseHelpFlag(cur)
      leadingFlag.rememberLeadingFlag(cur)
      inc i
      continue
    if isTrueBoolFlag(cur, "-v") or isTrueBoolFlag(cur, "--version"):
      return false
    if isFalseHelpOrVersionFlag(cur):
      leadingFlag.rememberLeadingFlag(cur)
      i += 1
      continue
    if cur == "--":
      return false
    if policyGlobals:
      if cur == "--context=default" or
          (cur == "--context" and i + 1 < args.len and args[i + 1] == "default"):
        # A non-default context selects a configured Podman connection.
        leadingFlag.rememberLeadingFlag(cur)
        i += (if cur == "--context": 2 else: 1)
        continue
      if cur == "-D" or cur.startsWith("-D=") or cur == "--debug" or cur.startsWith("--debug="):
        leadingFlag.rememberLeadingFlag(cur)
        inc i
        continue
    var matched = false
    for flag in podmanGlobalBooleanFlags:
      if cur == flag or cur.startsWith(flag & "="):
        leadingFlag.rememberLeadingFlag(cur)
        if isStoreOrRemoteFlag(cur):
          canLocalPushScan = false
        i += 1
        matched = true
        break
    if matched:
      continue
    for flag in podmanGlobalValueFlags:
      if cur == flag:
        if i + 1 >= len(args):
          return false
        leadingFlag.rememberLeadingFlag(cur)
        if isStoreOrRemoteFlag(cur):
          canLocalPushScan = false
        if flag == "--config":
          dockerConfig = args[i + 1]
        i += 2
        matched = true
        break
      if cur.startsWith(flag & "="):
        if flag == "--config":
          dockerConfig = cur[flag.len + 1 .. ^1]
        leadingFlag.rememberLeadingFlag(cur)
        if isStoreOrRemoteFlag(cur):
          canLocalPushScan = false
        i += 1
        matched = true
        break
    if matched:
      continue
    if cur == "-c":
      if i + 1 >= len(args):
        return false
      leadingFlag.rememberLeadingFlag(cur)
      canLocalPushScan = false
      i += 2
      continue
    if cur.startsWith("-c") and len(cur) > 2:
      leadingFlag.rememberLeadingFlag(cur)
      canLocalPushScan = false
      i += 1
      continue
    return false
  return true

proc isUnknownGlobalFlag(cur: string): bool =
  ## Whether skipGlobalFlags stopped at `cur` because it is not a documented
  ## global flag, rather than help/version, `--`, or a missing operand.
  if not cur.startsWith("-") or cur == "-" or cur == "--" or cur == "-c":
    return false
  for flag in ["-h", "--help", "-v", "--version"]:
    if isTrueBoolFlag(cur, flag):
      return false
  return cur notin podmanGlobalValueFlags

proc hiddenFlagNeedsOperand(flag: string): Option[bool] =
  if flag in podmanHiddenValueFlags:
    return some(true)
  if '=' in flag or flag in podmanHiddenBooleanFlags:
    return some(false)
  if flag.startsWith("-") and not flag.startsWith("--"):
    # In a short cluster, the first value flag consumes the rest of the
    # token, or the next argument when the value flag ends the cluster.
    for i in 1 ..< flag.len:
      case flag[i]
      of 'c', 'H': return some(i == flag.high)
      of 'D', 'r': discard
      else: return none(bool)
    return some(false)
  return none(bool)

proc skipLeadingFlags(args: var seq[string], i: var int,
                      leadingFlag: var Option[SafeFlagName],
                      unknownFlag: var Option[SafeFlagName],
                      canLocalPushScan, leadingHelp: var bool,
                      dockerConfig: var string, stepOverUnknown, policyGlobals: bool): bool =
  ## skipGlobalFlags, optionally stepping over flags Chalk does not know
  ## (hidden ones such as `--context`, or newer Podman releases) so policy can
  ## still recognize the build or push they precede.
  while true:
    if skipGlobalFlags(args, i, leadingFlag, canLocalPushScan, leadingHelp, dockerConfig, policyGlobals):
      return true
    if not stepOverUnknown or not isUnknownGlobalFlag(args[i]):
      return false
    if unknownFlag.isNone():
      unknownFlag = safeFlagName(args[i])
    canLocalPushScan = false
    let flag = args[i]
    i += 1
    let needsOperand = hiddenFlagNeedsOperand(flag)
    if needsOperand.isSome():
      if needsOperand.get():
        if i == args.len:
          return false
        i += 1
      continue
    # The flag's arity is unknown. Take the next word as its operand unless it
    # names a Podman command, so `--bool run --name build` stays a `run`.
    if i < len(args) and
        not args[i].startsWith("-") and args[i] notin podmanCommandNames:
      i += 1

proc noticeTarget(originalArgs: seq[string],
                  stepOverUnknown = false, policyGlobals = false): Option[NoticeTarget] =
  var
    args             = originalArgs
    leadingHelp      = false
    i                = 0
    leadingFlag      = none(SafeFlagName)
    unknownFlag      = none(SafeFlagName)
    canLocalPushScan = true
    isFarm           = false
    dockerConfig     = ""
  template skipFlags(j: untyped): bool =
    skipLeadingFlags(args, j, leadingFlag, unknownFlag, canLocalPushScan, leadingHelp,
                     dockerConfig, stepOverUnknown, policyGlobals or stepOverUnknown)
  if not skipFlags(i):
    return none(NoticeTarget)

  if i >= len(args):
    return none(NoticeTarget)
  var
    operation: Option[PodmanOperation]
    argStart = i + 1
  case args[i]
  of "build": operation = some(poBuild)
  of "push":  operation = some(poPush)
  of "pull":  operation = some(poPull)
  of "image":
    var j = i + 1
    if not skipFlags(j) or j >= len(args):
      return none(NoticeTarget)
    argStart = j + 1
    case args[j]
    of "build": operation = some(poBuild)
    of "push":  operation = some(poPush)
    of "pull":  operation = some(poPull)
    else:        return none(NoticeTarget)
  of "buildx":
    var j = i + 1
    if not skipFlags(j) or j >= len(args) or args[j] != "build":
      return none(NoticeTarget)
    operation = some(poBuild)
    argStart = j + 1
  of "farm":
    var j = i + 1
    if not skipFlags(j) or j >= len(args) or args[j] != "build":
      return none(NoticeTarget)
    operation = some(poBuild)
    argStart = j + 1
    isFarm = true
  else:
    return none(NoticeTarget)

  if commandHelp(args, argStart, operation.get(), leadingHelp):
    return none(NoticeTarget)
  return some(NoticeTarget(
    operation:        operation.get(),
    leadingFlag:      leadingFlag,
    unknownFlag:      unknownFlag,
    argStart:         argStart - (args.len - originalArgs.len),
    canLocalPushScan: canLocalPushScan,
    isFarm:           isFarm,
    dockerConfig:     dockerConfig,
  ))

const fallbackConfidentialFlags = [
  "--build-arg",
  "--secret",
  "--ssh",
  "--env",
  "--build-context",
  "--sbom-scanner-command",
  "--creds",
  "--decryption-key",
  "--encryption-key",
  "--sign-by-sigstore-private-key",
  "--sign-passphrase-file",
  "--cert-dir",
]

proc redactFallbackArgs(args: seq[string]): tuple[
    reportArgs: seq[string],
    confidentialArgs: seq[PodmanConfidentialArg],
  ] =
  result.reportArgs = args
  var
    i         = 0
    afterDash = false
  while i < len(args):
    let cur = args[i]
    if not afterDash and cur == "--":
      afterDash = true
      i += 1
      continue
    var handled = false
    if not afterDash:
      for flag in fallbackConfidentialFlags:
        let prefix = flag & "="
        if cur == flag:
          if i + 1 < len(args) and args[i + 1] != "--":
            let val = args[i + 1]
            result.confidentialArgs.add(PodmanConfidentialArg(
              flag: flag,
              value: val,
            ))
            if flag == "--build-context":
              let eq = val.find('=')
              if eq > 0 and eq < len(val) - 1:
                let rhs = val[eq + 1 .. ^1]
                if rhs != sanitizeContextRef(rhs):
                  result.confidentialArgs.add(PodmanConfidentialArg(
                    flag: flag,
                    value: rhs,
                  ))
            result.reportArgs[i + 1] = redactedArgText
            i += 2
            handled = true
          break
        elif cur.startsWith(prefix):
          let value = cur[len(prefix) .. ^1]
          if value != "":
            result.confidentialArgs.add(PodmanConfidentialArg(
              flag: flag,
              value: value,
            ))
            if flag == "--build-context":
              let eq = value.find('=')
              if eq > 0 and eq < len(value) - 1:
                let rhs = value[eq + 1 .. ^1]
                if rhs != sanitizeContextRef(rhs):
                  result.confidentialArgs.add(PodmanConfidentialArg(
                    flag: flag,
                    value: rhs,
                  ))
            result.reportArgs[i] = prefix & redactedArgText
          i += 1
          handled = true
          break
    if not handled:
      # Redact credentialed or query-bearing positional URLs (such as
      # `podman build https://user:secret@git.example/repo.git?token=canary`).
      if "://" in cur:
        let sanitized = sanitizeContextRef(cur)
        if sanitized != cur:
          result.confidentialArgs.add(PodmanConfidentialArg(
            flag:  "context",
            value: cur,
          ))
          result.reportArgs[i] = sanitized
      i += 1

proc quietPassThrough(args: seq[string]): PodmanRoute =
  return PodmanRoute(
    kind:         prPassThrough,
    skip:         none(PodmanSkip),
    originalArgs: args,
  )

proc passThrough(args: seq[string], reason: PodmanSkipReason): PodmanRoute =
  let targetOpt = noticeTarget(args)
  if targetOpt.isNone():
    return quietPassThrough(args)
  let target = targetOpt.get()
  let redacted = redactFallbackArgs(args)
  return PodmanRoute(
    kind: prPassThrough,
    skip: some(PodmanSkip(
      operation: target.operation,
      reason:    reason,
    )),
    originalArgs:     args,
    reportArgs:       redacted.reportArgs,
    confidentialArgs: redacted.confidentialArgs,
  )

proc unmatchedPassThrough(args: seq[string],
                          stepOverUnknown = false): PodmanRoute =
  let targetOpt = noticeTarget(args, stepOverUnknown)
  if targetOpt.isNone():
    return quietPassThrough(args)
  let target = targetOpt.get()
  let redacted = redactFallbackArgs(args)
  let reason =
    if target.unknownFlag.isSome():
      PodmanSkipReason(
        kind: psrUnsupportedFlag,
        flag: target.unknownFlag,
      )
    elif target.leadingFlag.isSome():
      PodmanSkipReason(
        kind: psrUnsupportedFlag,
        flag: target.leadingFlag,
      )
    else:
      PodmanSkipReason(kind: psrUnsupportedCommandForm)
  return PodmanRoute(
    kind:             prPassThrough,
    skip:             some(PodmanSkip(operation: target.operation, reason: reason)),
    originalArgs:     args,
    reportArgs:       redacted.reportArgs,
    confidentialArgs: redacted.confidentialArgs,
  )

proc unsupportedFlagReason(raw: string): PodmanSkipReason =
  return PodmanSkipReason(
    kind: psrUnsupportedFlag,
    flag: safeFlagName(raw),
  )

proc invalidFlagReason(raw: string): PodmanSkipReason =
  return PodmanSkipReason(
    kind: psrInvalidFlag,
    flag: safeFlagName(raw),
  )

proc looksRemoteContext(value: string): bool =
  if value == "-" or value == "":
    return true
  if "://" in value:
    return true
  if value.startsWith("git@"):
    return true
  if value.endsWith(".git"):
    return true
  # Buildah clones `github.com/...` even when a same-named local path exists.
  # https://github.com/containers/buildah/blob/v1.45.2/define/types.go#L198-L204
  if value.startsWith("github.com/"):
    return true
  return false

type
  BuildFlagArity = enum
    bfaBare,
    bfaValue,
    bfaOptionalValue
  BuildFlagRole = enum
    bfrForward,
    bfrQuiet,
    bfrConfidential,
    bfrFile,
    bfrTag,
    bfrPlatform,
    bfrFormat,
    bfrIidFile,
    bfrBuildContext,
    bfrTarget,
    bfrPull,
    bfrAuthfile,
    bfrCacheFrom,
    bfrCacheTo,
    bfrLayers,
    bfrSquash,
    bfrSquashAll,
    bfrSkipUnusedStages,
    bfrSbomLast,
    bfrSbomScannerCommand
  BuildFlagSpec = object
    names: seq[string]
    arity: BuildFlagArity
    role:  BuildFlagRole
  FlagMatchKind = enum
    fmNone, fmBare, fmInline, fmSeparated, fmMissingValue, fmInvalidValue
  FlagMatch = object
    spec:         BuildFlagSpec
    kind:         FlagMatchKind
    value:        string
    valueIndex:   int
    equalsPrefix: string
    consumed:     int
    flagName:     string

const buildFlags = [
  BuildFlagSpec(names: @["-f", "--file"],    arity: bfaValue,         role: bfrFile),
  BuildFlagSpec(names: @["-t", "--tag"],     arity: bfaValue,         role: bfrTag),
  BuildFlagSpec(names: @["--platform"],      arity: bfaValue,         role: bfrPlatform),
  BuildFlagSpec(names: @["--format"],        arity: bfaValue,         role: bfrFormat),
  BuildFlagSpec(names: @["--iidfile"],       arity: bfaValue,         role: bfrIidFile),
  BuildFlagSpec(names: @["--build-context"], arity: bfaValue,         role: bfrBuildContext),
  BuildFlagSpec(names: @["--target"],        arity: bfaValue,         role: bfrTarget),
  BuildFlagSpec(names: @["--pull"],          arity: bfaOptionalValue, role: bfrPull),
  BuildFlagSpec(names: @["--build-arg"],     arity: bfaValue,         role: bfrConfidential),
  BuildFlagSpec(names: @["--secret"],        arity: bfaValue,         role: bfrConfidential),
  BuildFlagSpec(names: @["--ssh"],           arity: bfaValue,         role: bfrConfidential),
  BuildFlagSpec(names: @["--env"],           arity: bfaValue,         role: bfrConfidential),
  BuildFlagSpec(names: @["--label"],         arity: bfaValue,         role: bfrForward),
  BuildFlagSpec(names: @["--cache-from"],    arity: bfaValue,         role: bfrCacheFrom),
  BuildFlagSpec(names: @["--cache-to"],      arity: bfaValue,         role: bfrCacheTo),
  BuildFlagSpec(names: @["--skip-unused-stages"],
                                             arity: bfaBare,          role: bfrSkipUnusedStages),
  BuildFlagSpec(names: @["--network"],       arity: bfaValue,         role: bfrForward),
  BuildFlagSpec(names: @["--annotation"],    arity: bfaValue,         role: bfrForward),
  BuildFlagSpec(names: @["--no-cache"],      arity: bfaBare,          role: bfrForward),
  BuildFlagSpec(names: @["-q", "--quiet"],   arity: bfaBare,          role: bfrQuiet),
  BuildFlagSpec(names: @["--layers"],        arity: bfaBare,          role: bfrLayers),
  BuildFlagSpec(names: @["--rm"],            arity: bfaBare,          role: bfrForward),
  BuildFlagSpec(names: @["--force-rm"],      arity: bfaBare,          role: bfrForward),
  BuildFlagSpec(names: @["--squash"],        arity: bfaBare,          role: bfrSquash),
  BuildFlagSpec(names: @["--squash-all"],    arity: bfaBare,          role: bfrSquashAll),
  BuildFlagSpec(names: @["--authfile"],      arity: bfaValue,         role: bfrAuthfile),
  BuildFlagSpec(names: @["--sbom"],          arity: bfaValue,         role: bfrSbomLast),
  BuildFlagSpec(names: @["--sbom-scanner-image"],
                                             arity: bfaValue,         role: bfrSbomLast),
  BuildFlagSpec(names: @["--sbom-scanner-command"],
                                             arity: bfaValue,         role: bfrSbomScannerCommand),
  BuildFlagSpec(names: @["--sbom-merge-strategy"],
                                             arity: bfaValue,         role: bfrSbomLast),
  BuildFlagSpec(names: @["--sbom-output"],   arity: bfaValue,         role: bfrSbomLast),
  BuildFlagSpec(names: @["--sbom-image-output"],
                                             arity: bfaValue,         role: bfrSbomLast),
  BuildFlagSpec(names: @["--sbom-purl-output"],
                                             arity: bfaValue,         role: bfrSbomLast),
  BuildFlagSpec(names: @["--sbom-image-purl-output"],
                                             arity: bfaValue,         role: bfrSbomLast),
]

proc canonicalFlagName(spec: BuildFlagSpec): string =
  for name in spec.names:
    if name.startsWith("--"):
      return name
  return spec.names[0]

proc isExplicitBool(value: string): bool =
  return isExplicitTrueBool(value) or isExplicitFalseBool(value)

proc parsePullPolicy(value: string): Option[BasePullPolicy] =
  case value
  of "always": some(bppAlways)
  of "missing": some(bppMissing)
  of "never": some(bppNever)
  of "newer": some(bppNewer)
  else: none(BasePullPolicy)

proc parseNamedContext(raw: string): Option[string] =
  let eq = raw.find('=')
  if eq <= 0 or eq == len(raw) - 1:
    return none(string)
  return some(raw[0 ..< eq])

proc matchBuildFlag(args: seq[string], i: int): FlagMatch =
  let cur = args[i]
  for spec in buildFlags:
    for name in spec.names:
      let prefix = name & "="
      if cur == name:
        result.spec = spec
        result.flagName = canonicalFlagName(spec)
        case spec.arity
        of bfaBare, bfaOptionalValue:
          result.kind = fmBare
          result.valueIndex = -1
          result.consumed = 1
        of bfaValue:
          if i + 1 >= len(args) or args[i + 1] == "--":
            result.kind = fmMissingValue
            result.consumed = 1
          elif args[i + 1].startsWith("-"):
            result.kind = fmInvalidValue
            result.consumed = 1
          else:
            result.kind = fmSeparated
            result.value = args[i + 1]
            result.valueIndex = i + 1
            result.consumed = 2
        return
      if cur.startsWith(prefix):
        result.spec = spec
        result.flagName = canonicalFlagName(spec)
        result.kind = fmInline
        result.value = cur[len(prefix) .. ^1]
        result.valueIndex = i
        result.equalsPrefix = prefix
        result.consumed = 1
        case spec.arity
        of bfaBare:
          if not isExplicitBool(result.value):
            result.kind = fmInvalidValue
        of bfaOptionalValue:
          if parsePullPolicy(result.value).isNone():
            result.kind = fmInvalidValue
        of bfaValue:
          discard
        return
  result.kind = fmNone
  result.consumed = 0

type
  TransferFlagArity = enum
    tfaBoolean,
    tfaValue
  TransferFlagRole = enum
    tfrForward,
    tfrAuthfile,
    tfrConfidential
  TransferFlagSpec = object
    names:      seq[string]
    operations: set[PodmanRouteKind]
    arity:      TransferFlagArity
    role:       TransferFlagRole
  TransferFlagMatch = object
    spec:         TransferFlagSpec
    found:        bool
    valid:        bool
    value:        string
    valueIndex:   int
    equalsPrefix: string
    consumed:     int
    flagName:     string

const transferFlags = [
  # Options shared by podman-push(1) and podman-pull(1).
  TransferFlagSpec(names: @["--authfile"],
                   operations: {prPush, prPull}, arity: tfaValue,
                   role: tfrAuthfile),
  TransferFlagSpec(names: @["--cert-dir"],
                   operations: {prPush, prPull}, arity: tfaValue,
                   role: tfrForward),
  TransferFlagSpec(names: @["--creds"],
                   operations: {prPush, prPull}, arity: tfaValue,
                   role: tfrConfidential),
  TransferFlagSpec(names: @["--disable-content-trust"],
                   operations: {prPush, prPull}, arity: tfaBoolean,
                   role: tfrForward),
  TransferFlagSpec(names: @["-q", "--quiet"],
                   operations: {prPush, prPull}, arity: tfaBoolean,
                   role: tfrForward),
  TransferFlagSpec(names: @["--retry"],
                   operations: {prPush, prPull}, arity: tfaValue,
                   role: tfrForward),
  TransferFlagSpec(names: @["--retry-delay"],
                   operations: {prPush, prPull}, arity: tfaValue,
                   role: tfrForward),
  TransferFlagSpec(names: @["--tls-verify"],
                   operations: {prPush, prPull}, arity: tfaBoolean,
                   role: tfrForward),

  # podman-pull(1) options.
  TransferFlagSpec(names: @["-a", "--all-tags"], operations: {prPull},
                   arity: tfaBoolean, role: tfrForward),
  TransferFlagSpec(names: @["--arch"], operations: {prPull},
                   arity: tfaValue, role: tfrForward),
  TransferFlagSpec(names: @["--decryption-key"], operations: {prPull},
                   arity: tfaValue, role: tfrConfidential),
  TransferFlagSpec(names: @["--os"], operations: {prPull},
                   arity: tfaValue, role: tfrForward),
  TransferFlagSpec(names: @["--platform"], operations: {prPull},
                   arity: tfaValue, role: tfrForward),
  TransferFlagSpec(names: @["--policy"], operations: {prPull},
                   arity: tfaValue, role: tfrForward),
  TransferFlagSpec(names: @["--variant"], operations: {prPull},
                   arity: tfaValue, role: tfrForward),

  # podman-push(1) options.
  TransferFlagSpec(names: @["--compress"], operations: {prPush},
                   arity: tfaBoolean, role: tfrForward),
  TransferFlagSpec(names: @["--compression-format"], operations: {prPush},
                   arity: tfaValue, role: tfrForward),
  TransferFlagSpec(names: @["--compression-level"], operations: {prPush},
                   arity: tfaValue, role: tfrForward),
  TransferFlagSpec(names: @["--digestfile"], operations: {prPush},
                   arity: tfaValue, role: tfrForward),
  TransferFlagSpec(names: @["--encrypt-layer"], operations: {prPush},
                   arity: tfaValue, role: tfrForward),
  TransferFlagSpec(names: @["--encryption-key"], operations: {prPush},
                   arity: tfaValue, role: tfrConfidential),
  TransferFlagSpec(names: @["--force-compression"], operations: {prPush},
                   arity: tfaBoolean, role: tfrForward),
  TransferFlagSpec(names: @["-f", "--format"], operations: {prPush},
                   arity: tfaValue, role: tfrForward),
  TransferFlagSpec(names: @["--remove-signatures"], operations: {prPush},
                   arity: tfaBoolean, role: tfrForward),
  TransferFlagSpec(names: @["--sign-by"], operations: {prPush},
                   arity: tfaValue, role: tfrForward),
  TransferFlagSpec(names: @["--sign-by-sigstore"], operations: {prPush},
                   arity: tfaValue, role: tfrForward),
  TransferFlagSpec(names: @["--sign-by-sigstore-private-key"],
                   operations: {prPush}, arity: tfaValue, role: tfrConfidential),
  TransferFlagSpec(names: @["--sign-by-sq-fingerprint"], operations: {prPush},
                   arity: tfaValue, role: tfrForward),
  TransferFlagSpec(names: @["--sign-passphrase-file"], operations: {prPush},
                   arity: tfaValue, role: tfrConfidential),
]

type SubcommandFlagKind = enum
  sfkUnknown, sfkBool, sfkValue

proc subcommandFlagKind(flag: string, operation: PodmanOperation): SubcommandFlagKind =
  if flag == "-c" or flag in podmanGlobalValueFlags or flag in podmanHiddenValueFlags:
    return sfkValue
  if flag in podmanGlobalBooleanFlags or flag in podmanHiddenBooleanFlags:
    return sfkBool
  case operation
  of poBuild:
    for spec in buildFlags:
      if flag in spec.names:
        return if spec.arity == bfaValue: sfkValue else: sfkBool
  of poPush, poPull:
    let routeKind = if operation == poPush: prPush else: prPull
    for spec in transferFlags:
      if routeKind in spec.operations and flag in spec.names:
        return if spec.arity == tfaValue: sfkValue else: sfkBool
  return sfkUnknown

proc commandHelp(args: seq[string], start: int,
                 operation: PodmanOperation, leadingHelp: bool): bool =
  result = leadingHelp
  var i = start
  while i < len(args):
    let cur = args[i]
    if cur == "--":
      break
    if isTrueBoolFlag(cur, "-h") or isTrueBoolFlag(cur, "--help"):
      result = true
    elif isFalseHelpFlag(cur):
      result = false
    if cur.startsWith("-") and cur != "-" and '=' notin cur:
      case subcommandFlagKind(cur, operation)
      of sfkValue:
        # Skip the flag's operand so values like `--label -h`,
        # `--digestfile -h`, or `--cdi-spec-dir -h` are not mistaken for help.
        i += 2
        continue
      of sfkBool:
        i += 1
        continue
      of sfkUnknown:
        # An unlisted bare flag (e.g. `--unsetenv -h`, `--logfile -h`) may take
        # an operand; fail closed instead of treating the following `-h`/`--help`
        # token as a help request that would bypass policy enforcement.
        if i + 1 < len(args) and
            (isTrueBoolFlag(args[i + 1], "-h") or isTrueBoolFlag(args[i + 1], "--help")):
          i += 2
          continue
    i += 1

proc canonicalTransferFlag(spec: TransferFlagSpec): string =
  for name in spec.names:
    if name.startsWith("--"):
      return name
  return spec.names[0]

proc matchTransferFlag(args: seq[string], i: int,
                       operation: PodmanRouteKind): TransferFlagMatch =
  let cur = args[i]
  for spec in transferFlags:
    if operation notin spec.operations:
      continue
    for name in spec.names:
      let prefix = name & "="
      if cur == name:
        result.found = true
        result.valid = true
        result.spec = spec
        result.flagName = canonicalTransferFlag(spec)
        result.consumed = 1
        result.valueIndex = -1
        if spec.arity == tfaValue:
          if i + 1 >= len(args) or args[i + 1] == "--" or
              (args[i + 1].startsWith("-") and args[i + 1] != "-"):
            result.valid = false
          else:
            result.value = args[i + 1]
            result.valueIndex = i + 1
            result.consumed = 2
        return
      if cur.startsWith(prefix):
        result.found = true
        result.valid = true
        result.spec = spec
        result.flagName = canonicalTransferFlag(spec)
        result.value = cur[len(prefix) .. ^1]
        result.valueIndex = i
        result.equalsPrefix = prefix
        result.consumed = 1
        if spec.arity == tfaBoolean and not isExplicitBool(result.value):
          result.valid = false
        return

proc classifyTransfer(args: seq[string], kind: PodmanRouteKind,
                      maxPositionals: int): PodmanRoute =
  ## Find the image operand of a push or pull.
  ##
  ## Only documented options with known arity are consumed. Any other option
  ## passes through because guessing its arity could mistake its value for the
  ## image operand. Confidential option values remain in originalArgs for the
  ## engine and are replaced in reportArgs before collection starts.
  var
    positionals:     seq[string]
    confidential:    seq[PodmanConfidentialArg]
    reportArgs       = args
    i                = 1
    afterDash        = false
    authfile         = ""
  while i < len(args):
    let cur = args[i]
    if not afterDash and cur == "--":
      afterDash = true
      i += 1
      continue
    if not afterDash and cur.startsWith("-") and cur != "-":
      let matched = matchTransferFlag(args, i, kind)
      if not matched.found:
        return passThrough(args, unsupportedFlagReason(cur))
      if not matched.valid:
        return passThrough(args, invalidFlagReason(matched.flagName))
      case matched.spec.role
      of tfrForward:
        discard
      of tfrAuthfile:
        authfile = matched.value
      of tfrConfidential:
        if matched.value != "":
          confidential.add(PodmanConfidentialArg(
            flag: matched.flagName,
            value: matched.value,
          ))
          if matched.equalsPrefix != "":
            reportArgs[matched.valueIndex] =
              matched.equalsPrefix & redactedArgText
          else:
            reportArgs[matched.valueIndex] = redactedArgText
      i += matched.consumed
      continue
    positionals.add(cur)
    i += 1

  if len(positionals) < 1 or len(positionals) > maxPositionals:
    return passThrough(args, PodmanSkipReason(kind: psrOperandUnavailable))
  let image = positionals[0]
  if image == "" or image == "-" or "://" in image:
    return passThrough(args, PodmanSkipReason(kind: psrUnsupportedReference))
  return PodmanRoute(
    kind:             kind,
    originalArgs:     args,
    reportArgs:       reportArgs,
    confidentialArgs: confidential,
    image:            image,
    authfile:         authfile,
    destination: (
      if kind == prPush and len(positionals) == 2:
        some(positionals[1])
      else:
        none(string)
    ),
  )

proc classifyPodmanArgs*(args: seq[string],
                         allowImplicitFileContext = false,
                         stepOverUnknownGlobals = false): PodmanRoute =
  ## `stepOverUnknownGlobals` is for policy mode: a build or push behind an
  ## unrecognized leading flag then gets a skip (evaluated under
  ## `policy.on_error`) instead of a quiet passthrough.
  if len(args) == 0:
    return quietPassThrough(args)
  # `podman push IMAGE [DESTINATION]`, `podman pull IMAGE`
  if args[0] == "push":
    return classifyTransfer(args, prPush, 2)
  if args[0] == "pull":
    return classifyTransfer(args, prPull, 1)
  if args[0] != "build":
    return unmatchedPassThrough(args, stepOverUnknownGlobals)

  var
    i              = 1
    fileArg        = ""
    platform       = ""
    imageFormat    = ""
    quietOutput    = false
    target         = ""
    iidFile        = ""
    fileValueIndex = -1
    filePrefix     = ""
    fileSeen       = false
    platformSeen   = false
    formatSeen     = false
    targetSeen     = false
    pullSeen       = false
    dashDashIndex  = -1
    tags: seq[string]
    contextNames: seq[string]
    buildArgs      = newOrderedTable[string, string]()
    extraContexts  = newOrderedTable[string, string]()
    cacheFrom: seq[string]
    cacheTo: seq[string]
    layers           = none(bool)
    squash           = false
    squashAllSeen    = false
    skipUnusedStages = none(bool)
    confidentialArgs: seq[PodmanConfidentialArg]
    pullPolicy     = bppMissing
    reportArgs     = args
    sbom           = PodmanSbomNativeOutputs()
    authfile       = ""
    positionals: seq[tuple[index: int, value: string]]

  proc redactValue(index: int, equalsPrefix, flag, value: string) =
    confidentialArgs.add(PodmanConfidentialArg(flag: flag, value: value))
    if equalsPrefix != "":
      reportArgs[index] = equalsPrefix & redactedArgText
    else:
      reportArgs[index] = redactedArgText

  while i < len(args):
    let cur = args[i]
    if dashDashIndex < 0 and cur == "--":
      dashDashIndex = i
      i += 1
      continue
    if dashDashIndex >= 0 or not cur.startsWith("-") or cur == "-":
      positionals.add((i, cur))
      i += 1
      continue
    let matched = matchBuildFlag(args, i)
    case matched.kind
    of fmNone:
      return passThrough(args, unsupportedFlagReason(cur))
    of fmMissingValue, fmInvalidValue:
      return passThrough(args, invalidFlagReason(matched.flagName))
    of fmBare, fmInline, fmSeparated:
      let value = matched.value
      case matched.spec.role
      of bfrForward:
        discard
      of bfrQuiet:
        quietOutput = matched.kind == fmBare or isExplicitTrueBool(value)
      of bfrConfidential:
        if value == "":
          return passThrough(args, invalidFlagReason(matched.flagName))
        if matched.flagName == "--build-arg":
          let eq = value.find('=')
          if eq > 0:
            buildArgs[value[0 ..< eq]] = value[eq + 1 .. ^1]
          elif eq < 0:
            # Podman deletes an unset bare arg, so the ARG default applies
            # even after an earlier `K=v`.
            # https://github.com/containers/podman/blob/v5.7.1/cmd/podman/common/build.go#L345-L358
            if existsEnv(value):
              buildArgs[value] = getEnv(value)
            else:
              buildArgs.del(value)
        redactValue(matched.valueIndex, matched.equalsPrefix,
                    matched.flagName, value)
      of bfrFile:
        if fileSeen:
          return passThrough(args, invalidFlagReason("--file"))
        fileSeen = true
        fileArg = value
        fileValueIndex = matched.valueIndex
        filePrefix = matched.equalsPrefix
      of bfrTag:
        if value == "":
          return passThrough(args, invalidFlagReason("--tag"))
        tags.add(value)
      of bfrPlatform:
        if platformSeen:
          return passThrough(args, invalidFlagReason("--platform"))
        platformSeen = true
        platform = value
      of bfrFormat:
        if formatSeen:
          return passThrough(args, invalidFlagReason("--format"))
        formatSeen = true
        imageFormat = value
      of bfrIidFile:
        if value == "":
          return passThrough(args, invalidFlagReason("--iidfile"))
        iidFile = value
      of bfrBuildContext:
        let name = parseNamedContext(value)
        if name.isNone():
          return passThrough(args, invalidFlagReason("--build-context"))
        let contextName = name.get()
        if contextName in contextNames:
          return passThrough(args, invalidFlagReason("--build-context"))
        contextNames.add(contextName)
        let eq = value.find('=')
        let rhs = value[eq + 1 .. ^1]
        extraContexts[contextName] = rhs
        redactValue(matched.valueIndex, matched.equalsPrefix,
                    matched.flagName, value)
        if rhs != "" and rhs != sanitizeContextRef(rhs):
          # Also track credentialed/query-bearing RHS values separately so
          # retained state redaction catches decoded URLs without `name=`.
          confidentialArgs.add(PodmanConfidentialArg(
            flag:  matched.flagName,
            value: rhs,
          ))
      of bfrTarget:
        if targetSeen or value == "":
          return passThrough(args, invalidFlagReason("--target"))
        targetSeen = true
        target = value
      of bfrPull:
        if pullSeen:
          return passThrough(args, invalidFlagReason("--pull"))
        pullSeen = true
        if matched.kind == fmBare:
          pullPolicy = bppAlways
        else:
          pullPolicy = parsePullPolicy(value).get()
      of bfrAuthfile:
        authfile = value
      of bfrCacheFrom:
        if value != "":
          cacheFrom.add(value)
      of bfrCacheTo:
        if value != "":
          cacheTo.add(value)
      of bfrLayers:
        layers = some(matched.kind == fmBare or isExplicitTrueBool(value))
      of bfrSquash:
        squash = matched.kind == fmBare or isExplicitTrueBool(value)
      of bfrSquashAll:
        squashAllSeen = true
      of bfrSkipUnusedStages:
        skipUnusedStages = some(matched.kind == fmBare or isExplicitTrueBool(value))
      of bfrSbomLast:
        case matched.flagName
        of "--sbom":
          sbom.preset = value
        of "--sbom-scanner-image":
          sbom.scannerImage = value
        of "--sbom-merge-strategy":
          sbom.mergeStrategy = value
        of "--sbom-output":
          if value == "":
            return passThrough(args, invalidFlagReason("--sbom-output"))
          sbom.hostOutput = value
        of "--sbom-image-output":
          if value == "":
            return passThrough(args, invalidFlagReason("--sbom-image-output"))
          sbom.imageOutput = value
        of "--sbom-purl-output":
          sbom.purlHostOutput = value
        of "--sbom-image-purl-output":
          sbom.purlImageOutput = value
        else:
          discard
      of bfrSbomScannerCommand:
        if value == "":
          return passThrough(args, invalidFlagReason("--sbom-scanner-command"))
        sbom.scannerCommands.add(value)
        redactValue(matched.valueIndex, matched.equalsPrefix,
                    matched.flagName, value)
      i += matched.consumed

  # Podman turns layers off for --squash, and for any --squash-all unless
  # --layers is given, so --cache-from/--cache-to are then unused.
  # https://github.com/containers/podman/blob/v5.7.1/cmd/podman/common/build.go#L362-L384
  if squash or (squashAllSeen and layers.isNone()):
    layers = some(false)
  if fileSeen and (fileArg == "" or fileArg == "-"):
    return passThrough(args, invalidFlagReason("--file"))
  if platformSeen and parseCommandPlatform(platform).isNone():
    return passThrough(args, invalidFlagReason("--platform"))
  if formatSeen and imageFormat.toLowerAscii() notin ["oci", "docker"]:
    return passThrough(args, invalidFlagReason("--format"))
  var
    contextValue = ""
    contextIndex = -1
  if len(positionals) == 1:
    contextValue = positionals[0].value
    contextIndex = positionals[0].index
  elif allowImplicitFileContext and len(positionals) == 0 and fileSeen:
    if looksRemoteContext(fileArg):
      return passThrough(args, PodmanSkipReason(kind: psrNonLocalContext))
    let implicitDir = parentDir(fileArg)
    contextValue = if implicitDir == "": "." else: implicitDir
  else:
    return passThrough(args, PodmanSkipReason(kind: psrOperandUnavailable))
  if looksRemoteContext(contextValue):
    return passThrough(args, PodmanSkipReason(kind: psrNonLocalContext))

  return PodmanRoute(
    kind:             prInstrument,
    originalArgs:     args,
    reportArgs:       reportArgs,
    confidentialArgs: confidentialArgs,
    authfile:         authfile,
    spec: PodmanBuildSpec(
      originalArgs:       args,
      reportArgs:         reportArgs,
      confidentialArgs:   confidentialArgs,
      contextArg:         contextValue,
      containerfileArg:   fileArg,
      tags:               tags,
      requestedPlatform:  parseCommandPlatform(platform),
      quietOutput:        quietOutput,
      target:             target,
      customerIidFile:    iidFile,
      contextNames:       contextNames,
      buildArgs:          buildArgs,
      extraContexts:      extraContexts,
      cacheFrom:          cacheFrom,
      cacheTo:            cacheTo,
      layers:             layers,
      skipUnusedStages:   skipUnusedStages,
      pullPolicy:         pullPolicy,
      fileValueIndex:     fileValueIndex,
      fileEqualsPrefix:   filePrefix,
      contextIndex:       contextIndex,
      dashDashIndex:      dashDashIndex,
      sbom:               sbom,
      authfile:           authfile,
    ),
  )

proc nativePolicyBuildArgs*(args: seq[string], spec: PodmanBuildSpec): Option[seq[string]] =
  if spec.requiredPolicyBases.len == 0:
    return some(args)
  # Podman --from only overrides the first FROM. Keep the original argument
  # order, including global flags, build aliases and the -- delimiter.
  let target = noticeTarget(args, policyGlobals = true)
  if spec.requiredPolicyBases.len != 1 or 0 notin spec.requiredPolicyBases or
      target.isNone() or target.get().operation != poBuild:
    return none(seq[string])
  let base = spec.requiredPolicyBases[0]
  if spec.extraContexts != nil and base in spec.extraContexts:
    return none(seq[string]) # Buildah substitutes named contexts after --from.
  var bound = args
  bound.insert("--from=" & base, target.get().argStart)
  return some(bound)

proc classifyPodmanPolicySubcommand*(args: seq[string]): tuple[
    route: Option[PodmanRoute],
    canLocalPushScan: bool,
  ] =
  ## For passthrough Podman invocations with supported leading global flags,
  ## recognized aliases (`podman image build`, `podman image push`,
  ## `podman buildx build`, `podman --log-level=error build`,
  ## `podman --remote build`, etc.), or implicit build context with `-f`,
  ## strip the prefix and classify the inner `build` or `push` subcommand so
  ## policy evaluation inspects real subjects and registry targets instead of
  ## falling back to a generic collection error.
  let targetOpt = noticeTarget(args, policyGlobals = true)
  if targetOpt.isNone():
    return (none(PodmanRoute), false)
  let target = targetOpt.get()
  if target.operation notin {poBuild, poPush}:
    return (none(PodmanRoute), false)
  if target.isFarm:
    return (none(PodmanRoute), false)
  let opName = if target.operation == poBuild: "build" else: "push"
  var
    normalized = @[opName]
    afterDash  = false
  for idx in target.argStart ..< len(args):
    let tok = args[idx]
    if not afterDash and tok == "--":
      afterDash = true
      normalized.add(tok)
      continue
    if not afterDash and isFalseHelpFlag(tok):
      # Strip no-op `--help=false` / `-h=false` so policy still inspects the
      # real Containerfile or push destination instead of falling back to on_error.
      continue
    normalized.add(tok)
  var inner = classifyPodmanArgs(normalized, allowImplicitFileContext = true)
  if inner.kind == prInstrument:
    inner.spec.dockerConfig = target.dockerConfig
  if inner.kind in {prInstrument, prPush}:
    return (some(inner), target.canLocalPushScan)
  return (none(PodmanRoute), false)
