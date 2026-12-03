##
## Copyright (c) 2023-2025, Crash Override, Inc.
##
## This file is part of Chalk
## (see https://crashoverride.com/docs/chalk)
##

## Chalk reporting logic.

import "."/[
  chalkjson,
  collect,
  config,
  object_store/api,
  policy/configuration,
  policy/state,
  policy/summary,
  reportcache,
  run_management,
  sinks,
  types,
  utils/sink_impls,
]

proc topicSubscribe*(args: seq[Box], state = ConfigState(nil)): Option[Box] =
  if doingTestRun:
    return some(pack(true))

  if state != nil:
    let level = attrGetOpt[string](state, "log_level")
    if level.isSome():
      setLogLevel(level.get())

  let
    topic  = unpack[string](args[0])
    config = unpack[string](args[1])
    `rec?` = getSinkConfigByName(config)

  if `rec?`.isNone():
    error(config & ": unknown sink configuration while subscribing for topic " & topic)
    return some(pack(false))

  let record = `rec?`.get()
  if not record.enabled:
    warn(config & ": sink is not enabled and cannot be subscribed for topic " & topic)
    return some(pack(false))

  let `topic?` = subscribe(topic, record)
  if `topic?`.isNone():
    error(topic & ": unknown topic")
    return some(pack(false))

  return some(pack(true))

proc topicUnsubscribe*(args: seq[Box], unused: ConfigState): Option[Box] =
  if doingTestRun:
    return some(pack(true))

  let
    topic  = unpack[string](args[0])
    config = unpack[string](args[1])
    `rec?` = getSinkConfigByName(config)

  if `rec?`.isNone(): return some(pack(false))

  return some(pack(unsubscribe(topic, `rec?`.get())))

proc setPerChalkReports(tmpl: string, key: string, chalks: seq[ChalkObj]) =
  var reports = seq[Box](@[])

  for chalk in chalks:
    if not chalk.isMarked() and len(chalk.collectedData) == 0:
      continue
    let oneReport = objectifyByTemplate(
      chalk.collectedData.filterByTemplate(tmpl),
      chalk.objectsData,
      tmpl,
    )
    if len(oneReport) != 0:
      reports.add(pack(oneReport))

  if len(reports) != 0:
    hostInfo[key] = pack(reports)
    forceReportKeys([key])
  elif key in hostInfo:
    hostInfo.del(key)

proc buildHostReport*(tmpl: string): string =
  setPerChalkReports(tmpl, "_CHALKS",              getAllChalks())
  setPerChalkReports(tmpl, "_COLLECTED_ARTIFACTS", getAllArtifacts())
  return objectifyByTemplate(
    hostInfo.filterByTemplate(tmpl),
    objectsData,
    tmpl,
  ).toJson(tmpl)

proc buildHostReportForChalk(chalk: ChalkObj, tmpl: string): string =
  setPerChalkReports(tmpl, "_CHALKS",              @[chalk])
  setPerChalkReports(tmpl, "_COLLECTED_ARTIFACTS", getAllArtifacts())
  return objectifyByTemplate(
    hostInfo.filterByTemplate(tmpl),
    objectsData,
    tmpl,
  ).toJson(tmpl)

proc doCommandReport(topic: string) =
  let
    unmarked       = getUnmarked()
    reportTemplate = getReportTemplate()

  trace(reportTemplate & ": Generating command report.")
  if len(unmarked) != 0:
    hostInfo["_UNMARKED"] = pack(unmarked)

  if getPerChalkReports():
    for chalk in getAllChalks():
      let report = buildHostReportForChalk(chalk, reportTemplate)
      if report != "":
        safePublish(topic, report)
  else:
    let report = buildHostReport(reportTemplate)
    if report != "":
      safePublish(topic, report)

proc doEmbeddedReport(): Box =
  let
    unmarked       = getUnmarked()
    reportTemplate = getReportTemplate()

  setPerChalkReports(reportTemplate, "_CHALKS",              getAllChalks())
  setPerChalkReports(reportTemplate, "_COLLECTED_ARTIFACTS", getAllArtifacts())

  if len(unmarked) != 0:
    hostInfo["_UNMARKED"] = pack(unmarked)
  else:
    if "_UNMARKED" in hostInfo:
      hostInfo.del("_UNMARKED")

  if "_CHALKS" in hostInfo:
    hostInfo["_CHALKS"]
  else:
    pack[seq[Box]](@[])

proc activeCustomReportTopics*(): seq[string] =
  let commandName = getBaseCommandName()
  for topic in getChalkSubsections("custom_report"):
    let spec = "custom_report." & topic
    let enabledOpt = attrGetOpt[bool](spec & ".enabled")
    if enabledOpt.isNone() or not enabledOpt.get():
      continue
    let useWhen = attrGet[seq[string]](spec & ".use_when")
    if commandName notin useWhen and "*" notin useWhen:
      continue
    if topic == "audit" and not attrGet[bool]("publish_audit"):
      continue
    result.add(topic)

type ReportSinkRedirect = tuple[
  config: SinkConfig,
  implementation: SinkImplementation,
]

proc addReportSink(sinks: var seq[SinkConfig], config: SinkConfig) =
  var current = config
  while current != nil and current notin sinks:
    sinks.add(current)
    let fallbackName = getFallbackName(current.name)
    if fallbackName == "":
      break
    let fallback = getSinkConfigByName(fallbackName)
    if fallback.isNone():
      break
    current = fallback.get()

proc reportSinks(topic: string): seq[SinkConfig] =
  if topic in allTopics:
    for config in allTopics[topic].getSubscribers():
      result.addReportSink(config)

  for customTopic in activeCustomReportTopics():
    let spec = "custom_report." & customTopic
    for configName in attrGet[seq[string]](spec & ".sink_configs"):
      let config = getSinkConfigByName(configName)
      if config.isSome():
        result.addReportSink(config.get())

proc redirectReportStdout(topic: string): seq[ReportSinkRedirect] =
  let stderrImplementation = getSinkImplementation("stderr")
  if stderrImplementation.isNone():
    raise newException(ValueError,
                       "stderr sink implementation is unavailable")

  for config in reportSinks(topic):
    if config.mySink.name != "stdout":
      continue
    result.add((config, config.mySink))
    config.mySink = stderrImplementation.get()

proc restoreReportSinks(redirects: seq[ReportSinkRedirect]) =
  for redirect in redirects:
    redirect.config.mySink = redirect.implementation

proc doCustomReporting(beforeCommand = false, afterOthers = false) =
  for topic in activeCustomReportTopics():
    trace(topic & ": checking custom report")
    let spec = "custom_report." & topic
    if attrGetOpt[bool](spec & ".before_command").get(false) != beforeCommand:
      continue
    if attrGetOpt[bool](spec & ".after_others").get(false) != afterOthers:
      continue
    var sinkConfs = attrGet[seq[string]](spec & ".sink_configs")

    discard registerTopic(topic)

    if len(sinkConfs) == 0 and topic notin ["audit", "chalk_usage_stats"]:
      warn("Report '" & topic & "' has no configured sinks.  Skipping.")

    let templateToUse  = getReportTemplate(spec)

    for sinkConfName in sinkConfs:
      if isRuntimeDisabled(sinkConfName):
        trace(sinkConfName & ": skipping runtime-disabled sink for topic " & topic)
        continue
      let res = topicSubscribe((@[pack(topic), pack(sinkConfName)])).get()
      if not unpack[bool](res):
        warn("Report '" & topic & "' sink config is invalid. Skipping.")

    trace(topic & ": generating custom report")
    let perChalk = attrGetOpt[bool](spec & ".per_chalk").get(false)
    let chalks = getAllChalks()
    if perChalk and chalks.len > 0:
      for chalk in chalks:
        let report = buildHostReportForChalk(chalk, templateToUse)
        if report != "":
          safePublish(topic, report)
    elif not perChalk or attrGetOpt[bool](spec & ".report_if_empty").get(false):
      let report = buildHostReport(templateToUse)
      if report != "":
        safePublish(topic, report)

proc doPolicyReporting() =
  # published at most once per run, alongside whichever report
  # ("report" or "fail") ends the docker command
  if policyOutcome == nil or policyOutcome.published:
    return
  policyOutcome.published = true
  trace("policy: generating policy report")
  # _ACTION_ID is unique per report (see its keyspec), so the policy report
  # gets its own instead of reusing the docker command's. The two reports are
  # correlated via BUILD_URI and _POLICY_BUILD.
  withActionId(newActionId()):
    let report = buildHostReport(policyReportTemplate())
    if report != "":
      safePublish("policy", report)

proc doPolicySummary() =
  try:
    writePolicySummary(presignedUploadLocations("policy"))
  except CatchableError:
    warn("policy: could not write the GitHub step summary: " & getCurrentExceptionMsg())

proc doPolicyOnlyReporting*(reportStdoutToStderr = false) =
  ## Publish only the `"policy"` topic report and write `GITHUB_STEP_SUMMARY`,
  ## without emitting a command `"report"` or custom reports. Used before
  ## passthrough `execve` hand-offs where the wrapped command has not run yet.
  let redirects =
    if reportStdoutToStderr: redirectReportStdout("policy")
    else:                    @[]
  try:
    if not inSubscan():
      collectRunTimeHostInfo()
      doPolicyReporting()
      doPolicySummary()
  finally:
    restoreReportSinks(redirects)

proc doReportingImpl(
    topic                = "report",
    clearState           = false,
    writeCache           = true,
    reportStdoutToStderr = false,
) =
  let redirects =
    if reportStdoutToStderr: redirectReportStdout(topic)
    else:                    @[]
  try:
    if inSubscan():
      let ctx = getCurrentCollectionCtx()
      ctx.report = doEmbeddedReport()
    else:
      let
        skipCommand = attrGet[bool]("skip_command_report")
        skipCustom  = attrGet[bool]("skip_custom_reports")
      if skipCommand and skipCustom:
        return
      collectRunTimeHostInfo()
      if not skipCustom:
        try:
          doCustomReporting(beforeCommand = true)
        except:
          error("custom reporting before command failed: " & getCurrentExceptionMsg())
          dumpExOnDebug()
      if skipCommand:
        info("Skipping the command report as per the `skip_command_report` directive")
      else:
        doCommandReport(topic)
      if not skipCustom:
        doCustomReporting()
      doPolicyReporting()
      doPolicySummary()
      if not skipCustom:
        doCustomReporting(afterOthers = true)
      if writeCache:
        writeReportCache()
      else:
        clearReportCache()
    if clearState:
      clearReportingState()
  finally:
    restoreReportSinks(redirects)


proc doReporting*(
    topic      = "report",
    clearState = false,
    writeCache = true,
) {.exportc, cdecl.} =
  doReportingImpl(topic, clearState, writeCache)

proc doReportingWithStdoutRedirected*(
    topic      = "report",
    clearState = false,
    writeCache = true,
) =
  doReportingImpl(topic, clearState, writeCache,
                  reportStdoutToStderr = true)
