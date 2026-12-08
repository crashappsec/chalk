##
## Copyright (c) 2026, Crash Override, Inc.
##
## This file is part of Chalk
## (see https://crashoverride.com/docs/chalk)
##

import std/[
  os,
]
import ".."/[
  attestation_api,
  chalkjson,
  collect,
  config,
  plugin_api,
  reportcache,
  run_management,
  types,
  utils/files,
  utils/exec,
  utils/json,
]
import "../docker"/[ids, policy as docker_policy, util]
import "./cmdline"
import "./chalk_platform"
import "./exec" as podman_exec
import "./host"
import "./image"
import "./inject"
import "./notice"
import "./platform"
import "./policy"
import "./report"
import "./run"
import "./scan"
import "./sbom"
import "./transfer"
import "./types" as podman_types

proc redactCollectedArgs(spec: podman_types.PodmanBuildSpec,
                         chalk: ChalkObj = nil) =
  redactPodmanRetainedState(spec.confidentialArgs)
  if chalk != nil:
    redactPodmanReportFields(chalk.collectedData, spec.confidentialArgs)

proc doPodmanReporting(spec: podman_types.PodmanBuildSpec, topic: string,
                       chalk: ChalkObj = nil) =
  if chalk != nil:
    redactPodmanReportFields(chalk.collectedData, spec.confidentialArgs)
  doPodmanReporting(
    spec.reportArgs,
    spec.confidentialArgs,
    topic,
    spec.quietOutput,
  )

proc reportAttemptFailure(spec: podman_types.PodmanBuildSpec, status: int): int =
  setExitCode(status)
  try:
    doPodmanReporting(spec, "fail")
  except:
    discard
  return status

proc nativeArgsOrStop(args: Option[seq[string]], reportArgs: seq[string],
                      confidential: seq[podman_types.PodmanConfidentialArg],
                      quiet: bool): seq[string] =
  if args.isNone():
    podmanPolicyBlocked(reportArgs, confidential, quiet,
      "podman: refusing native fallback because --from cannot bind all policy-approved base images")
  return args.get()

proc failOpenOriginal(exe: string, spec: podman_types.PodmanBuildSpec,
                      step: PodmanAttemptStep,
                      attemptStatus = none(int)): int =
  let args = nativeArgsOrStop(nativePolicyBuildArgs(spec.originalArgs, spec),
                              spec.reportArgs, spec.confidentialArgs, spec.quietOutput)
  emitPodmanRetryStart(step, attemptStatus)
  let retried = runAttached(exe, args)
  if isCancellation(retried):
    return cancellationExit(retried)
  let status = childStatus(retried)
  if status == 0:
    emitPodmanRetryResult(NativeRetryResult(kind: nrSucceeded))
  else:
    emitPodmanRetryResult(NativeRetryResult(kind: nrExited, status: status))
  return reportAttemptFailure(spec, status)

proc preparePodmanChalk(spec: podman_types.PodmanBuildSpec,
                        target: ChalkPlatform,
                        baseChalk: ChalkObj): Option[ChalkObj] =
  let chalk = newChalk(
    name         = primaryTag(spec),
    resourceType = {ResourceImage},
    codec        = getPluginByName("podman"),
    chalkId      = dockerGenerateChalkId(),
  )
  chalk.baseChalk = baseChalk
  let baseImage = parseImage(spec.startup.rootImage, defaultTag = "")
  let dict = chalk.collectedData
  dict.setIfNeeded("DOCKER_BASE_IMAGE", spec.startup.rootImage)
  dict.setIfNeeded("DOCKER_BASE_IMAGE_REPO", baseImage.repo)
  dict.setIfNeeded("DOCKER_BASE_IMAGE_REGISTRY", baseImage.registry)
  dict.setIfNeeded("DOCKER_BASE_IMAGE_NAME", baseImage.name)
  dict.setIfNeeded("DOCKER_BASE_IMAGE_TAG", baseImage.tag)
  dict.setIfNeeded("DOCKER_BASE_IMAGE_DIGEST", baseImage.digest)
  if baseChalk != nil:
    dict.setIfNeeded("DOCKER_BASE_IMAGE_CONFIG_DIGEST", baseChalk.imageId.extractDockerHash())
    if baseChalk.extract != nil:
      dict.setIfNeeded("DOCKER_BASE_IMAGE_CHALK", baseChalk.extract)
      dict.setIfNeeded("DOCKER_BASE_IMAGE_METADATA_ID", baseChalk.extract.getOrDefault("METADATA_ID"))
  chalk.collectedData.setIfNeeded("DOCKER_FILE", spec.containerfileText)
  chalk.collectedData.setIfNeeded("DOCKERFILE_PATH", spec.resolvedContainerfile)
  chalk.collectedData.setIfNeeded("DOCKER_CONTEXT", spec.contextArg)
  chalk.collectedData.setIfNeeded("DOCKER_PLATFORM", $target)
  chalk.collectedData.setIfNeeded("DOCKER_PLATFORMS", @[$target])
  if len(spec.tags) > 0:
    chalk.collectedData.setIfNeeded("DOCKER_TAGS", spec.tags)
  if spec.target != "":
    chalk.collectedData.setIfSubscribed("DOCKER_TARGET", spec.startup.stageAlias)
  populatePodmanMarkPolicyMetadata(spec, baseChalk, dict, some(target))
  redactCollectedArgs(spec)
  collectChalkTimeArtifactInfo(chalk)
  redactCollectedArgs(spec, chalk)
  return some(chalk)

proc finalizePodmanMark(spec: podman_types.PodmanBuildSpec,
                        chalk: ChalkObj,
                        ws: podman_types.PodmanWorkspace,
                        addedLabels: OrderedTableRef[string, string]) =
  # Serialize /chalk.json before adding post-wrap build-mutation fields so
  # embedded metadata matches what collectChalkTimeArtifactInfo hashed/signed
  # (mirroring Docker's collectBeforeBuild ordering in src/docker/build.nim).
  let mark = chalk.getChalkMarkAsStr()
  writeFile(ws.assetContext / "chalk.json", mark)
  discard chmodFilePermissions(ws.assetContext / "chalk.json", "0444")
  chalk.marked = true
  chalk.collectedData.setIfNeeded("DOCKER_FILE_CHALKED", ws.derivedText)
  chalk.collectedData.setIfNeeded("DOCKER_CHALK_ADDED_LABELS", addedLabels)
  redactCollectedArgs(spec, chalk)

proc finalizeImage(exe: string, spec: podman_types.PodmanBuildSpec,
                   ws: podman_types.PodmanWorkspace, chalk: ChalkObj,
                   snapshots: seq[podman_types.HostFileSnapshot],
                   workingDir: string,
                   cancellation: var Option[podman_types.ChildResult]): int =
  var imageId = ""
  if fileExists(ws.iidFile):
    imageId = extractDockerHash(tryToLoadFile(ws.iidFile).strip())
  if imageId == "" and primaryTag(spec) != "":
    let inspected = runCaptured(exe, @["image", "inspect", primaryTag(spec)])
    if isCancellation(inspected.child):
      return cancellationExit(inspected.child)
    if inspected.child.kind == podman_types.ceExited and
        inspected.child.exitCode == 0:
      try:
        imageId = extractDockerHash(parseJson(inspected.stdout)[0]{"Id"}.getStr())
      except:
        discard
  if imageId != "":
    chalk.imageId = imageId
    chalk.cachedEndingHash = imageId
    if chalk.name == "":
      # An untagged build has no other handle for the artifact.
      chalk.name = imageId
  collectLocalImageMetadata(exe, chalk, cancellation)
  if cancellation.isSome():
    return cancellationExit(cancellation.get())
  chalk.addToAllChalks()
  chalk.collectedData["_OP_ARTIFACT_CONTEXT"] = pack("build")
  maybeCollectNativeSbom(exe, spec, chalk, snapshots, workingDir, cancellation)
  if cancellation.isSome():
    return cancellationExit(cancellation.get())
  collectRunTimeArtifactInfo(chalk)
  try:
    doPodmanReporting(spec, "report", chalk)
  except:
    error("podman post-command: reporting failed")
  return 0

proc podmanContextDirs(spec: podman_types.PodmanBuildSpec): seq[string] =
  let mainCtx =
    if spec.resolvedContext != "": spec.resolvedContext
    else: spec.contextArg.localDir()
  if mainCtx != "":
    result.add(mainCtx)
  if spec.extraContexts != nil:
    for _, value in spec.extraContexts:
      if value.isImageContext():
        continue
      let dir = value.localDir()
      if dir != "" and dir notin result:
        result.add(dir)

proc beginAcceptedCollection(spec: podman_types.PodmanBuildSpec,
                             alreadyInitialized = false) =
  setFullCommandName("build")
  forceReportKeys(["_OP_ARTIFACT_TYPE", "PODMAN_IMAGE_ID"])
  setContextDirectories(podmanContextDirs(spec))
  loadAttestation(forceLoad = true, withPrivateKey = true)
  if not alreadyInitialized:
    initCollection()

proc podmanWrapEntrypointEnabled(): bool =
  # Some unit tests call runPodmanCommand without loading the configuration
  # stack. Preserve the production default in that narrow test environment.
  if con4mRuntime == nil:
    return true
  return attrGetOpt[bool]("podman.wrap_entrypoint").get(true)

proc virtualChalkEnabled(): bool =
  if con4mRuntime == nil:
    return false
  return attrGetOpt[bool]("virtual_chalk").get(false)

proc curiosityTemplateConfigured(templateRef: string): bool =
  if templateRef == "" or templateRef == "report_template.null":
    return false
  try:
    if attrGetOpt[bool](templateRef & ".key._X_BUILD_OBSERVABLES.use").get(false):
      return true
    if attrGetOpt[bool](templateRef & ".key._X_CURIOSITY_LOGS.use").get(false):
      return true
  except:
    discard
  return false

proc curiosityConfigPresent*(): bool =
  if con4mRuntime == nil:
    return false
  try:
    if curiosityTemplateConfigured(getReportTemplate()):
      return true
    if curiosityTemplateConfigured(getReportTemplate("outconf.env")):
      return true
    for name in getChalkSubsections("custom_report"):
      let report = "custom_report." & name
      if not attrGetOpt[bool](report & ".enabled").get(true):
        continue
      if curiosityTemplateConfigured(getReportTemplate(report)):
        return true
  except:
    discard
  return false

proc curiosityActiveInEnv*(): bool =
  return curiosityPreloadPresent() or
         getEnv("CURIOSITY_ROOT") != "" or
         getEnv("CURIOSITY_SOCKET_NAME") != ""

proc curiosityConfiguredOrActive*(): bool =
  return curiosityActiveInEnv() or curiosityConfigPresent()

proc maybeNotifyCuriosityIgnored(recordInReport: bool, notified: var bool) =
  if curiosityActiveInEnv():
    if not notified:
      emitPodmanCuriosityIgnoredNotice()
      notified = true
    if recordInReport:
      let msg = "podman: " & PodmanCuriosityNoticeText
      warn(msg)
      # Record in _OP_ERRORS even under the default chalk_log_level ("error"),
      # avoiding duplicates when chalkErrSink already captured the warn().
      if msg notin systemErrors:
        systemErrors.add(msg)
  elif recordInReport and curiosityConfigPresent():
    info("podman: " & PodmanCuriosityNoticeText)

proc runPodmanCommand*(exe: string, args: seq[string], chalkPath: string): int =
  var route = classifyPodmanArgs(args)
  if exe == "":
    var operation = none(PodmanOperation)
    case route.kind
    of prPassThrough:
      if route.skip.isSome():
        operation = some(route.skip.get().operation)
    of prInstrument:
      operation = some(poBuild)
    of prPush:
      operation = some(poPush)
    of prPull:
      operation = some(poPull)
    if operation.isSome():
      emitPodmanSkip(PodmanSkip(
        operation: operation.get(),
        reason: PodmanSkipReason(kind: psrNativeExecutableUnavailable),
      ))
    return 127

  var nativeArgs = some(args)
  proc passThroughReplacingSelf(reportArgs: seq[string],
                                confidential: seq[podman_types.PodmanConfidentialArg],
                                quiet = false) {.noreturn.} =
    let original = nativeArgsOrStop(nativeArgs, reportArgs, confidential, quiet)
    flushPodmanPolicyBeforePassThrough(reportArgs, confidential, quiet)
    execReplacingSelf(exe, original)

  var curiosityNotified = false
  # C execve stripping applies to every wrapped Podman command (build, run,
  # pull, push, passthrough) because rootless Podman networking (passt) can
  # deadlock under co-monitor outside builds as well; emit the operational
  # notice here so non-build commands never drop Curiosity silently.
  maybeNotifyCuriosityIgnored(recordInReport = false, notified = curiosityNotified)

  # Evaluate build/push policies BEFORE any instrumentation-eligibility or
  # passthrough exit (FROM scratch, podman.wrap_entrypoint = false,
  # virtual_chalk, cross-platform builds, unrecognized build/push flags,
  # command aliases, and supported leading global flags).
  if route.kind == prPassThrough and route.skip.isNone() and
      podmanPolicyEnabled():
    route = classifyPodmanArgs(args, stepOverUnknownGlobals = true)
  var
    collectionInitialized = false
    policyQuiet           = (if route.kind == prInstrument: route.spec.quietOutput else: false)
    policyConfidential    = route.confidentialArgs
  if podmanPolicyEnabled():
    proc evaluateParsedBuildPolicy(spec: var podman_types.PodmanBuildSpec,
                                   reportArgs: seq[string],
                                   confidentialArgs: seq[podman_types.PodmanConfidentialArg],
                                   canInspectLocalStore = true): Option[int] =
      ## Returns the exit code when a Podman child was interrupted.
      setFullCommandName("build")
      setArgs(reportArgs)
      forceReportKeys(["_OP_ARTIFACT_TYPE", "PODMAN_IMAGE_ID"])
      let ctxDirs = podmanContextDirs(spec)
      if len(ctxDirs) > 0:
        setContextDirectories(ctxDirs)
      var initErr = ""
      try:
        initCollection()
        collectionInitialized = true
      except CatchableError:
        initErr = "could not initialize build collection: " & getCurrentExceptionMsg()
      template stopIfCancelled() =
        let cancelled = podmanPolicyCancellation()
        if cancelled.isSome():
          return some(cancellationExit(cancelled.get()))
      try:
        evaluatePodmanBuildPolicies(spec, spec.requestedPlatform, exe, initErr = initErr,
                                    canInspectLocalStore = canInspectLocalStore)
        stopIfCancelled()
        nativeArgs = nativePolicyBuildArgs(args, spec)
      except PolicyViolation as e:
        stopIfCancelled()
        podmanPolicyBlocked(reportArgs, confidentialArgs,
                            spec.quietOutput, e.msg)
      except CatchableError as e:
        stopIfCancelled()
        try:
          evaluateFailedPodmanPolicies(
            "build",
            e.msg,
            podmanBuildInfo(spec, spec.requestedPlatform),
            spec.contextArg,
          )
        except PolicyViolation as pe:
          podmanPolicyBlocked(reportArgs, confidentialArgs,
                              spec.quietOutput, pe.msg)

    if route.kind == prInstrument:
      let cancelled = evaluateParsedBuildPolicy(route.spec, route.reportArgs,
                                                route.confidentialArgs)
      if cancelled.isSome():
        return cancelled.get()
    elif route.kind == prPassThrough and route.skip.isSome():
      let skip = route.skip.get()
      if skip.operation in {poBuild, poPush}:
        let sub = classifyPodmanPolicySubcommand(route.originalArgs)
        if sub.route.isSome() and sub.route.get().kind == prInstrument:
          var inner = sub.route.get()
          let mergedConf = route.confidentialArgs & inner.confidentialArgs
          policyConfidential = mergedConf
          policyQuiet = inner.spec.quietOutput
          let cancelled = evaluateParsedBuildPolicy(
            inner.spec, route.reportArgs, mergedConf,
            canInspectLocalStore = sub.canLocalPushScan)
          if cancelled.isSome():
            return cancelled.get()
        elif sub.route.isSome() and sub.route.get().kind == prPush:
          let inner = sub.route.get()
          let mergedConf = route.confidentialArgs & inner.confidentialArgs
          policyConfidential = mergedConf
          setFullCommandName("push")
          setArgs(route.reportArgs)
          var pushChalk: ChalkObj = nil
          if sub.canLocalPushScan:
            var scanCancel = none(podman_types.ChildResult)
            try:
              let scanned = scanPushImage(exe, inner.image, scanCancel)
              if scanCancel.isSome():
                return cancellationExit(scanCancel.get())
              if scanned.isSome():
                pushChalk = scanned.get()
            except CatchableError:
              discard
          try:
            evaluatePodmanPushPolicies(inner, pushChalk)
          except PolicyViolation as e:
            podmanPolicyBlocked(route.reportArgs, mergedConf, false, e.msg)
          except CatchableError as e:
            try:
              evaluateFailedPodmanPolicies("push", e.msg, podmanPushInfo(inner))
            except PolicyViolation as pe:
              podmanPolicyBlocked(route.reportArgs, mergedConf, false, pe.msg)
        else:
          let opName = if skip.operation == poBuild: "build" else: "push"
          setFullCommandName(opName)
          setArgs(route.reportArgs)
          try:
            evaluateFailedPodmanPolicies(
              opName,
              skipReasonMessage(skip),
              podmanFallbackInfo(opName, route.reportArgs),
            )
          except PolicyViolation as e:
            podmanPolicyBlocked(route.reportArgs, route.confidentialArgs, false, e.msg)

  let isBuild = route.kind == prInstrument or
                (route.kind == prPassThrough and route.skip.isSome() and
                 route.skip.get().operation == poBuild)
  if isBuild and virtualChalkEnabled():
    emitPodmanVirtualBuildNotice()
    passThroughReplacingSelf(route.reportArgs,
                             policyConfidential, policyQuiet)

  if route.kind == prInstrument and not podmanWrapEntrypointEnabled():
    passThroughReplacingSelf(route.spec.reportArgs,
                             route.spec.confidentialArgs, route.spec.quietOutput)

  if route.kind in {prInstrument, prPush, prPull}:
    setArgs(route.reportArgs)

  if route.kind == prPassThrough:
    if route.skip.isSome():
      emitPodmanSkip(route.skip.get())
    passThroughReplacingSelf(route.reportArgs,
                             policyConfidential, policyQuiet)

  case route.kind
  of prPull:
    return runPodmanPull(exe, route)
  of prPush:
    return runPodmanPush(exe, route)
  else:
    discard

  let resolved = resolvePodmanInputs(route.spec, chalkPath)
  if resolved.kind == pirRefused:
    emitPodmanSkip(PodmanSkip(operation: poBuild, reason: resolved.reason))
    passThroughReplacingSelf(route.spec.reportArgs,
                             route.spec.confidentialArgs, route.spec.quietOutput)
  var spec = resolved.spec
  disableReportCacheForRun()

  let info = runCaptured(exe, @["info", "--format", "json"])
  if isCancellation(info.child):
    return cancellationExit(info.child)
  if info.child.kind != podman_types.ceExited or info.child.exitCode != 0:
    try:
      beginAcceptedCollection(spec, collectionInitialized)
      collectionInitialized = true
    except:
      discard
    maybeNotifyCuriosityIgnored(recordInReport = true, notified = curiosityNotified)
    let status =
      if info.child.kind == podman_types.ceExited: some(info.child.exitCode)
      else: none(int)
    return failOpenOriginal(exe, spec, pasHostInspection, status)
  let hostPlatform = checkPodmanHost(info.stdout, resolved.target)
  if hostPlatform.kind == phrRefused:
    emitPodmanSkip(PodmanSkip(operation: poBuild,
                             reason: hostPlatform.reason))
    passThroughReplacingSelf(spec.reportArgs,
                             spec.confidentialArgs, spec.quietOutput)
  spec.guardNoNetwork = guardCanSkipNetwork(info.stdout)

  let
    fromPlatform = spec.startup.fromPlatform
    rootImage = spec.startup.rootImage
    rootIsScratch = rootImage == "scratch"
    declaredSkip = declaredPlatformSkip(fromPlatform, resolved.target)
  if declaredSkip.isSome():
    emitPodmanSkip(PodmanSkip(operation: poBuild,
                             reason: declaredSkip.get()))
    passThroughReplacingSelf(spec.reportArgs,
                             spec.confidentialArgs, spec.quietOutput)

  var
    cancellation = none(podman_types.ChildResult)
    inspected = none(InspectedBaseImage)
  # Platform compatibility is independent of startup inheritance: an explicit
  # ENTRYPOINT must not skip this check.
  if not rootIsScratch:
    let inspectRef = if spec.policyRootImage != "": spec.policyRootImage else: rootImage
    inspected = fetchBaseImage(exe, inspectRef, cancellation, resolved.target,
                               spec.pullPolicy,
                               spec.requestedPlatform, spec.startup.rootFromPlatform,
                               spec.startup.effectiveStageCount)
    if cancellation.isSome():
      return cancellationExit(cancellation.get())
  let base = decideFinalBase(rootImage, spec.requestedPlatform, fromPlatform,
                             inspected, resolved.target)
  if base.kind == fbdSkip:
    emitPodmanSkip(PodmanSkip(operation: poBuild, reason: base.reason))
    passThroughReplacingSelf(spec.reportArgs,
                             spec.confidentialArgs, spec.quietOutput)

  let startup = podman_exec.planStartup(spec.startup, base.root)
  if startup.kind == podman_exec.sprRefuse:
    emitPodmanSkip(PodmanSkip(
      operation: poBuild,
      reason:    PodmanSkipReason(kind: psrNoStartup),
    ))
    passThroughReplacingSelf(spec.reportArgs,
                             spec.confidentialArgs, spec.quietOutput)
  spec.startupPlan = some(startup.plan)

  try:
    beginAcceptedCollection(spec, collectionInitialized)
    collectionInitialized = true
  except:
    return failOpenOriginal(exe, spec, pasCollectionInitialization)
  maybeNotifyCuriosityIgnored(recordInReport = true, notified = curiosityNotified)

  # Collect chalk-time metadata and derive LABEL instructions before
  # preparePodmanBuild writes Containerfile.chalk so labels match Docker's
  # template output. addToAllChalks only runs in finalizeImage, so a fail-open
  # on workspace preparation does not leak a partial chalk into the fail report.
  var
    chalkOpt: Option[ChalkObj]
    labels: tuple[
      addedLabels: OrderedTableRef[string, string],
      instructions: seq[string],
    ]
  try:
    var baseChalk: ChalkObj
    if inspected.isSome():
      let scanned = scanPodmanImage(exe, inspected.get().imageId, cancellation)
      if cancellation.isSome():
        return cancellationExit(cancellation.get())
      if scanned.isSome():
        baseChalk = scanned.get()
        baseChalk.collectedData["_OP_ARTIFACT_CONTEXT"] = pack("base")
        baseChalk.addToAllArtifacts()
    chalkOpt = preparePodmanChalk(spec, resolved.target, baseChalk)
    if chalkOpt.isSome():
      labels = collectLabelInstructions(chalkOpt.get())
  except:
    return failOpenOriginal(exe, spec, pasMarkCreation)
  if chalkOpt.isNone():
    return failOpenOriginal(exe, spec, pasMarkCreation)
  let chalk = chalkOpt.get()
  spec.labelInstructions = labels.instructions

  let wsOpt = preparePodmanBuild(spec, chalkPath)
  if wsOpt.isNone():
    return failOpenOriginal(exe, spec, pasWorkspacePreparation)
  let ws = wsOpt.get()

  try:
    finalizePodmanMark(spec, chalk, ws, labels.addedLabels)
  except:
    return failOpenOriginal(exe, spec, pasMarkCreation)
  let workingDir = getCurrentDir()
  var snapshots: seq[podman_types.HostFileSnapshot]
  if isSubscribedKey("_IMAGE_SBOM") and hasNativeSbomDocument(spec.sbom):
    snapshots = snapshotSbomHostOutputs(spec.sbom, workingDir)

  var injected: podman_types.ChildResult
  try:
    injected = runAttached(exe, makeInjectedArgs(spec, ws))
  except:
    error("podman build outcome is unknown")
    return reportAttemptFailure(spec, 1)
  if isCancellation(injected):
    return cancellationExit(injected)
  if injected.kind != podman_types.ceExited:
    return reportAttemptFailure(spec, childStatus(injected))
  if injected.exitCode != 0:
    if injected.timedOut:
      return reportAttemptFailure(spec, injected.exitCode)
    return failOpenOriginal(exe, spec, pasInstrumentedBuild, some(injected.exitCode))

  try:
    let status = finalizeImage(exe, spec, ws, chalk, snapshots, workingDir,
                               cancellation)
    if status != 0:
      return status
  except:
    error("podman post-command: collection failed")
  return 0

proc runPodman*(args: seq[string]): int =
  return runPodmanCommand(resolvePodmanExe(), args, getMyAppPath())
