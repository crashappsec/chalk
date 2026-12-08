import std/[options, os, strutils, tables, tempfiles]
import ../../src/docker/cmdline as docker_cmdline
import ../../src/chalkjson
import ../../src/types
import ../../src/docker/[dockerfile, ids, policy_subjects]
import ../../src/policy/[api, engine, summary]
import ../../src/policy/rules/golden_images
import ../../src/podman/[binding, chalk_platform, cmdline, exec as podman_exec, notice, policy, report, types as podman_types]

proc linkInsertCommand(path: seq[string])
    {.exportc: "runCmdInsert", cdecl.} =
  discard

proc linkExtractCommand(path: seq[string])
    {.exportc: "runCmdExtract", cdecl.} =
  discard

proc linkDeleteCommand(path: seq[string])
    {.exportc: "runCmdDelete", cdecl.} =
  discard

template assertEq(a, b: untyped) =
  doAssert a == b, $a & " != " & $b

proc repos(input: PolicyInput): seq[string] =
  for s in input.subjects:
    result.add(s.source & ":" & s.image.repo)

proc pullRepos(input: PolicyInput): seq[string] =
  for s in input.pullRefs:
    result.add(s.source & ":" & s.image.repo)

proc testCmdlinePolicyFieldsAndRedaction() =
  putEnv("PODMAN_POLICY_ENV_ARG", "env-resolved-val")
  defer: delEnv("PODMAN_POLICY_ENV_ARG")

  let route = classifyPodmanArgs(@[
    "build",
    "--build-arg", "BASE_IMG=alpine:3.20",
    "--build-arg", "PODMAN_POLICY_ENV_ARG",
    "--build-arg", "SECRET_TOKEN=top-secret-42",
    "--build-context", "assets=docker-image://ghcr.io/org/assets:v2",
    "--cache-from", "type=registry,ref=ghcr.io/org/cache:in",
    "--cache-to", "type=registry,ref=ghcr.io/org/cache:out",
    "--skip-unused-stages=false",
    "-t", "registry.example.com/app:1",
    ".",
  ])
  doAssert route.kind == prInstrument
  let spec = route.spec
  assertEq(spec.buildArgs["BASE_IMG"], "alpine:3.20")
  assertEq(spec.buildArgs["PODMAN_POLICY_ENV_ARG"], "env-resolved-val")
  assertEq(spec.buildArgs["SECRET_TOKEN"], "top-secret-42")
  assertEq(spec.extraContexts["assets"], "docker-image://ghcr.io/org/assets:v2")
  assertEq(spec.contextNames, @["assets"])
  assertEq(spec.cacheFrom, @["type=registry,ref=ghcr.io/org/cache:in"])
  assertEq(spec.cacheTo, @["type=registry,ref=ghcr.io/org/cache:out"])
  doAssert spec.skipUnusedStages.isSome() and not spec.skipUnusedStages.get()

  # Confidential values remain redacted in reportArgs.
  let joinedReport = spec.reportArgs.join(" ")
  doAssert "top-secret-42" notin joinedReport
  doAssert "assets=docker-image://ghcr.io/org/assets:v2" notin joinedReport
  doAssert redactedArgText in joinedReport

  # Default bare --skip-unused-stages sets true.
  let bareSkip = classifyPodmanArgs(@["build", "--skip-unused-stages", "."])
  doAssert bareSkip.kind == prInstrument
  doAssert bareSkip.spec.skipUnusedStages.isSome() and bareSkip.spec.skipUnusedStages.get()

  # Unspecified --skip-unused-stages leaves none (defaults to reachable stages only).
  let defaultSkip = classifyPodmanArgs(@["build", "."])
  doAssert defaultSkip.kind == prInstrument
  doAssert defaultSkip.spec.skipUnusedStages.isNone()

proc testItem1RefusedMetadataAndOnError() =
  # Unrecognized build flag retains poBuild skip metadata and redacts secrets.
  let badFlag = classifyPodmanArgs(@[
    "build",
    "--build-arg", "API_KEY=do-not-leak-99",
    "--totally-unknown-flag",
    ".",
  ])
  doAssert badFlag.kind == prPassThrough
  doAssert badFlag.skip.isSome()
  assertEq(badFlag.skip.get().operation, poBuild)
  assertEq(badFlag.skip.get().reason.kind, psrUnsupportedFlag)
  doAssert "do-not-leak-99" notin badFlag.reportArgs.join(" ")
  doAssert redactedArgText in badFlag.reportArgs.join(" ")
  doAssert "unsupported podman flag" in skipReasonMessage(badFlag.skip.get())

  # Stdin Containerfile (-f -) classifies as poBuild passThrough with clear reason.
  let stdinCf = classifyPodmanArgs(@["build", "-f", "-", "."])
  doAssert stdinCf.kind == prPassThrough and stdinCf.skip.isSome()
  assertEq(stdinCf.skip.get().operation, poBuild)
  assertEq(stdinCf.skip.get().reason.kind, psrInvalidFlag)
  doAssert "--file" in skipReasonMessage(stdinCf.skip.get())

  # Leading global flag before push classifies as poPush passThrough.
  let globalPush = classifyPodmanArgs(@["--root", "/tmp/store", "push", "app:1"])
  doAssert globalPush.kind == prPassThrough and globalPush.skip.isSome()
  assertEq(globalPush.skip.get().operation, poPush)

  # policy.on_error governs failed policy evaluation: block vs allow.
  let dummyRule = PolicyRule(
    name: "golden_images",
    requiresAllSubjects: true,
    load: proc(): bool = true,
    check: proc(subjects: seq[PolicySubject]): seq[PolicyFinding] = @[],
  )
  let failedInput = PolicyInput(
    collectionFailed: true,
    errors: @[collectionError(skipReasonMessage(badFlag.skip.get()))],
  )
  let blockCfg = PolicyConfig(id: "p-block", mode: "enforce", onError: "block")
  let blockRes = evaluatePolicy(blockCfg, @[dummyRule], failedInput)
  assertEq(blockRes.result, "blocked")

  let allowCfg = PolicyConfig(id: "p-allow", mode: "enforce", onError: "allow")
  let allowRes = evaluatePolicy(allowCfg, @[dummyRule], failedInput)
  assertEq(allowRes.result, "error")

proc testSharedSubjectExtractionAndStageReachability() =
  let containerfile = """
# syntax=docker/dockerfile:1.7
ARG BASE_IMG=alpine:3.19
FROM busybox:1.36 AS unused_stage
RUN echo unused

FROM golang:1.22 AS builder
COPY --from=quay.io/org/tools:1.0 /tool /usr/local/bin/tool
RUN --mount=type=bind,from=ghcr.io/org/cache:v1,target=/cache true
RUN --mount=type=bind,from=assets,target=/assets true

FROM ${BASE_IMG} AS final
COPY --from=builder /usr/local/bin/tool /tool
"""
  let route = classifyPodmanArgs(@[
    "build",
    "--build-arg", "BASE_IMG=gcr.io/distroless/static:nonroot",
    "--build-context", "assets=docker-image://ghcr.io/org/assets:v2",
    "--cache-from", "type=registry,ref=ghcr.io/org/cache-in:1",
    "--cache-to", "type=registry,ref=ghcr.io/org/cache-out:1",
    ".",
  ])
  doAssert route.kind == prInstrument
  let ctx = newPodmanPolicyInvocation(route.spec, containerfile, "/tmp/Containerfile")

  # Default (--skip-unused-stages=true): unused_stage is skipped.
  var reachable = ctx.buildSubjects(allStages = false)
  reachable.addPullRefs(ctx)
  assertEq(reachable.repos(), @[
    "from:golang",
    "from:gcr.io/distroless/static",
    "copy_from:quay.io/org/tools",
    "mount_from:ghcr.io/org/cache",
    "mount_from:ghcr.io/org/assets",
  ])
  assertEq(reachable.pullRepos(), @[
    "syntax:docker/dockerfile",
    "cache_from:ghcr.io/org/cache-in",
  ])
  assertEq(ctx.buildPushTargets(), @["ghcr.io/org/cache-out:1"])

  # Explicit --skip-unused-stages=false: unused_stage is included.
  let allStages = ctx.buildSubjects(allStages = true)
  assertEq(allStages.repos(), @[
    "from:busybox",
    "from:golang",
    "from:gcr.io/distroless/static",
    "copy_from:quay.io/org/tools",
    "mount_from:ghcr.io/org/cache",
    "mount_from:ghcr.io/org/assets",
  ])

  # Multi-stage builder -> FROM scratch still reports banned builder subject.
  let scratchCf = """
FROM evil-registry.io/golang:1.22 AS builder
RUN echo build > /bin/app

FROM scratch
COPY --from=builder /bin/app /app
"""
  let scratchCtx = newPodmanPolicyInvocation(route.spec, scratchCf, "/tmp/Containerfile")
  assertEq(scratchCtx.buildSubjects(allStages = false).repos(), @["from:evil-registry.io/golang"])
  assertEq(scratchCtx.buildSubjects(allStages = false).subjects[0].image.registry, "evil-registry.io")

proc testItem2MarkMetadataAndPushParity() =
  let containerfile = """
FROM golang:1.22 AS builder
COPY --from=quay.io/org/tools:1.0 /tool /usr/local/bin/tool
RUN --mount=type=bind,from=assets,target=/assets true

FROM gcr.io/distroless/static:nonroot AS runtime
COPY --from=builder /usr/local/bin/tool /tool
"""
  var route = classifyPodmanArgs(@[
    "build",
    "--build-context", "assets=docker-image://ghcr.io/org/assets:v2",
    "-t", "local/app:dev",
    ".",
  ])
  doAssert route.kind == prInstrument
  var spec = route.spec
  spec.containerfileText = containerfile
  spec.resolvedContainerfile = "/tmp/Containerfile"

  let baseChalk = ChalkObj(
    imageId: "sha256:" & "1".repeat(64),
    collectedData: ChalkDict(),
    extract: ChalkDict(),
  )
  baseChalk.extract["METADATA_ID"] = pack("base-meta-123")

  let dict = ChalkDict()
  let prevKeys = subscribedKeys
  defer: subscribedKeys = prevKeys
  subscribedKeys["DOCKER_BASE_IMAGES"] = true
  subscribedKeys["DOCKER_COPY_IMAGES"] = true
  subscribedKeys["DOCKER_ADDITIONAL_CONTEXTS"] = true
  populatePodmanMarkPolicyMetadata(spec, baseChalk, dict)

  doAssert "DOCKER_BASE_IMAGES" in dict
  doAssert "DOCKER_COPY_IMAGES" in dict
  doAssert "DOCKER_ADDITIONAL_CONTEXTS" in dict

  # Verify golden schema matches Docker's exact formatBaseImages / formatCopyImages.
  let bases = unpack[ChalkDict](dict["DOCKER_BASE_IMAGES"])
  let runtimeBase = unpack[TableRef[string, string]](bases["runtime"])
  assertEq(runtimeBase["named_contexts"], "resolved")
  assertEq(runtimeBase["built"], "true")
  assertEq(runtimeBase["uri"], "gcr.io/distroless/static:nonroot")
  assertEq(runtimeBase["config_digest"], "1".repeat(64))
  assertEq(runtimeBase["metadata_id"], "base-meta-123")

  let copies = unpack[ChalkDict](dict["DOCKER_COPY_IMAGES"])
  let builderCopies = unpack[seq[ChalkDict]](copies["builder"])
  assertEq(builderCopies.len, 2)
  assertEq(unpack[string](builderCopies[0]["uri"]), "quay.io/org/tools:1.0")
  assertEq(unpack[string](builderCopies[1]["named_context"]), "docker-image://ghcr.io/org/assets:v2")
  doAssert unpack[bool](builderCopies[1]["mount"])

  let runtimeCopies = unpack[seq[ChalkDict]](copies["runtime"])
  assertEq(runtimeCopies.len, 1)
  doAssert unpack[bool](runtimeCopies[0]["from_stage"])

  # Round-trip through JSON (simulating /chalk.json read back on podman push / docker push).
  let markJson = pack(dict).boxToJson()
  let extracted = ChalkObj(extract: unpack[ChalkDict](parseJson(markJson).nimJsonToBox()))
  let pushed = pushInput(extracted, "local/app:dev")
  assertEq(pushed.errors.len, 0)
  assertEq(pushed.repos(), @[
    "from:golang",
    "from:gcr.io/distroless/static",
    "copy_from:quay.io/org/tools",
    "mount_from:ghcr.io/org/assets",
  ])

  # Unchalked image (nil) emits collection error for policy.on_error.
  let unchalked = pushInput(nil, "local/unchalked:1")
  assertEq(unchalked.errors.len, 1)
  assertEq(unchalked.errors[0].image, "local/unchalked:1")

  # podman push <src> <dst> extracts destination as push target; single arg uses image.
  let twoArgPush = classifyPodmanArgs(@["push", "local/app:dev", "ghcr.io/org/app:v1"])
  doAssert twoArgPush.kind == prPush
  assertEq(unpack[seq[string]](podmanPushInfo(twoArgPush)["tags"]), @["ghcr.io/org/app:v1"])

  let oneArgPush = classifyPodmanArgs(@["push", "ghcr.io/org/app:v1"])
  doAssert oneArgPush.kind == prPush
  assertEq(unpack[seq[string]](podmanPushInfo(oneArgPush)["tags"]), @["ghcr.io/org/app:v1"])

proc testReviewRegressionFixes() =
  # 1. Explicit empty --build-arg K= and host env non-shadowing.
  putEnv("PODMAN_SHADOW_BASE", "alpine:3.20")
  defer: delEnv("PODMAN_SHADOW_BASE")

  let explicitEmpty = classifyPodmanArgs(@["build", "--build-arg", "PODMAN_SHADOW_BASE=", "."])
  doAssert explicitEmpty.kind == prInstrument
  assertEq(explicitEmpty.spec.buildArgs["PODMAN_SHADOW_BASE"], "")
  let emptyCtx = newPodmanPolicyInvocation(
    explicitEmpty.spec,
    "ARG PODMAN_SHADOW_BASE=alpine:3.19\nFROM ${PODMAN_SHADOW_BASE:-evil.io/fallback:1}\n",
  )
  assertEq(emptyCtx.buildSubjects().repos(), @["from:evil.io/fallback"])

  let explicitOverride = classifyPodmanArgs(@[
    "build", "--build-arg", "PODMAN_SHADOW_BASE=evil.io/explicit:1", ".",
  ])
  let overrideCtx = newPodmanPolicyInvocation(
    explicitOverride.spec,
    "ARG PODMAN_SHADOW_BASE\nFROM ${PODMAN_SHADOW_BASE}\n",
  )
  assertEq(overrideCtx.buildSubjects().repos(), @["from:evil.io/explicit"])

  # 2. Push transport normalization (docker:// stripped, non-registry skipped).
  let dockerDestPush = classifyPodmanArgs(@["push", "local/app:1", "docker://evil.io/org/app:1"])
  doAssert dockerDestPush.kind == prPush
  assertEq(normalizePodmanPushTargets(dockerDestPush), @["evil.io/org/app:1"])

  let dirDestPush = classifyPodmanArgs(@["push", "local/app:1", "dir:/tmp/out"])
  doAssert dirDestPush.kind == prPush
  assertEq(normalizePodmanPushTargets(dirDestPush), newSeq[string]())

  let ociDestPush = classifyPodmanArgs(@["push", "local/app:1", "oci-archive:/tmp/out.tar"])
  doAssert ociDestPush.kind == prPush
  assertEq(normalizePodmanPushTargets(ociDestPush), newSeq[string]())

  # 3. Confidential --build-context URL sanitization + RHS tracking.
  let credCtxRoute = classifyPodmanArgs(@[
    "build",
    "--build-context", "assets=https://user:s3cret@git.example/repo.git?token=canary",
    ".",
  ])
  doAssert credCtxRoute.kind == prInstrument
  var hasRawRhs = false
  for arg in credCtxRoute.confidentialArgs:
    if arg.value == "https://user:s3cret@git.example/repo.git?token=canary":
      hasRawRhs = true
  doAssert hasRawRhs
  var credSpec = credCtxRoute.spec
  credSpec.containerfileText = "FROM alpine:3.20\nCOPY --from=assets /a /a\n"
  credSpec.resolvedContainerfile = "/tmp/Containerfile"
  let credDict = ChalkDict()
  let prevSub = subscribedKeys
  defer: subscribedKeys = prevSub
  subscribedKeys["DOCKER_BASE_IMAGES"] = true
  subscribedKeys["DOCKER_COPY_IMAGES"] = true
  subscribedKeys["DOCKER_ADDITIONAL_CONTEXTS"] = true
  populatePodmanMarkPolicyMetadata(credSpec, nil, credDict)
  let credJson = pack(credDict).boxToJson()
  doAssert "s3cret" notin credJson
  doAssert "canary" notin credJson
  doAssert "https://git.example/repo.git" in credJson

  # 4. commandHelp / noticeTarget bypass hardening.
  for bypassArgs in [
    @["build", "--help=false", "."],
    @["push", "--help=false", "img"],
    @["--help=false", "build", "."],
    @["--version=false", "push", "img"],
    @["build", "--label", "-h", "."],
    @["build", "--env", "-h", "."],
    @["push", "--digestfile", "-h", "img"],
    @["--noout", "build", "."],
    @["--cdi-spec-dir", "/etc/cdi", "build", "."],
    @["farm", "build", "."],
  ]:
    let r = classifyPodmanArgs(bypassArgs)
    doAssert r.kind == prPassThrough and r.skip.isSome(), $bypassArgs
  doAssert classifyPodmanArgs(@["build", "--help"]).skip.isNone()
  doAssert classifyPodmanArgs(@["build", "-h"]).skip.isNone()

  # 5. container-image://, docker://, and unknown schemes in --build-context.
  let imgCtxRoute = classifyPodmanArgs(@[
    "build",
    "--build-context", "base=container-image://evil.io/malware:1",
    "--build-context", "tool=docker://evil.io/tool:2",
    "--build-context", "arch=oci-archive:/tmp/arch.tar",
    ".",
  ])
  doAssert imgCtxRoute.kind == prInstrument
  let imgCtx = newPodmanPolicyInvocation(
    imgCtxRoute.spec,
    "FROM base\nCOPY --from=tool /t /t\nCOPY --from=arch /a /a\n",
  )
  let imgSubjects = imgCtx.buildSubjects()
  assertEq(imgSubjects.repos(), @["from:evil.io/malware", "copy_from:evil.io/tool"])
  assertEq(imgSubjects.errors.len, 1)

  # 6. Multiple unnamed stages do not collide in DOCKER_BASE_IMAGES.
  let multiUnnamed = newPodmanPolicyInvocation(
    classifyPodmanArgs(@["build", "."]).spec,
    "FROM evil.io/builder:1\nFROM alpine:3.20\nCOPY --from=0 /bin/app /app\n",
  )
  let unnamedBaseDict = multiUnnamed.formatBaseImages()
  doAssert "0" in unnamedBaseDict and "" in unnamedBaseDict
  let unnamedDict = ChalkDict()
  unnamedDict["DOCKER_BASE_IMAGES"] = pack(unnamedBaseDict)
  unnamedDict["DOCKER_COPY_IMAGES"] = pack(multiUnnamed.formatCopyImages())
  let unnamedJson = pack(unnamedDict).boxToJson()
  let unnamedExtracted = ChalkObj(extract: unpack[ChalkDict](parseJson(unnamedJson).nimJsonToBox()))
  let unnamedPush = pushInput(unnamedExtracted, "local/multi:1")
  assertEq(unnamedPush.errors.len, 0)
  assertEq(unnamedPush.repos(), @["from:evil.io/builder", "from:alpine"])

  # 7. Bound bbRegistryDigest propagates into DOCKER_BASE_IMAGES digest for push.
  var pinnedSpec = classifyPodmanArgs(@["build", "."]).spec
  pinnedSpec.containerfileText = "FROM alpine:3.20\nCMD [\"/bin/true\"]\n"
  pinnedSpec.resolvedContainerfile = "/tmp/Containerfile"
  let fakeDigest = "sha256:" & "a".repeat(64)
  pinnedSpec.startupPlan = some(podman_exec.StartupPlan(
    binding: BaseBinding(
      kind:          bbRegistryDigest,
      reference:     "docker.io/library/alpine@" & fakeDigest,
      imageId:       "b".repeat(64),
      proofPlatform: cpLinuxAmd64,
    ),
  ))
  let pinnedDict = ChalkDict()
  populatePodmanMarkPolicyMetadata(pinnedSpec, nil, pinnedDict)
  let pinnedBases = unpack[ChalkDict](pinnedDict["DOCKER_BASE_IMAGES"])
  let pinnedStage = unpack[TableRef[string, string]](pinnedBases[""])
  assertEq(pinnedStage["digest"], "a".repeat(64))

  # 8. Blocked Podman summary callout says `podman build` / `podman push`, not `docker`.
  let blockedRes = @[PolicyResult(
    id: "p1", mode: "enforce", onError: "block", result: "blocked",
    findings: @[PolicyFinding(rule: "golden_images", kind: "violation",
                              image: "evil.io/app:1", source: "from",
                              reason: "denied")],
  )]
  let buildSummary = renderPolicySummary(blockedRes, podmanBuildInfo(pinnedSpec, none(ChalkPlatform)))
  doAssert "`podman build` stopped" in buildSummary, buildSummary
  doAssert "`docker build`" notin buildSummary, buildSummary
  let pushSummary = renderPolicySummary(blockedRes, podmanPushInfo(dockerDestPush))
  doAssert "`podman push` stopped" in pushSummary, pushSummary
  doAssert "`docker push`" notin pushSummary, pushSummary

  # 10. Encryption and sigstore key flags redacted on accepted podman push.
  let encPush = classifyPodmanArgs(@[
    "push",
    "--encryption-key", "jwe:/tmp/key.pub",
    "--sign-by-sigstore-private-key", "/tmp/sig.key",
    "--sign-passphrase-file", "/tmp/pass.txt",
    "local/app:1",
  ])
  doAssert encPush.kind == prPush
  let encReport = encPush.reportArgs.join(" ")
  doAssert "/tmp/key.pub" notin encReport
  doAssert "/tmp/sig.key" notin encReport
  doAssert "/tmp/pass.txt" notin encReport
  assertEq(encPush.confidentialArgs.len, 3)

  # 11. --sbom-scanner-image added to pullRefs.
  let sbomRoute = classifyPodmanArgs(@[
    "build", "--sbom-scanner-image", "evil.io/syft:1", ".",
  ])
  doAssert sbomRoute.kind == prInstrument
  var sbomInput = PolicyInput()
  sbomInput.addPodmanSbomScannerRef(sbomRoute.spec)
  assertEq(sbomInput.pullRepos(), @["sbom_scanner:evil.io/syft"])

  # 12. Recognized aliases and leading global flags unwrap for real policy evaluation.
  let imgBuild = classifyPodmanPolicySubcommand(@["image", "build", "-t", "app:1", "."])
  doAssert imgBuild.route.isSome() and imgBuild.route.get().kind == prInstrument
  let logBuild = classifyPodmanPolicySubcommand(@["--log-level=error", "build", "."])
  doAssert logBuild.route.isSome() and logBuild.route.get().kind == prInstrument
  let remotePush = classifyPodmanPolicySubcommand(@["--remote", "push", "local/app:1", "evil.io/app:1"])
  doAssert remotePush.route.isSome() and remotePush.route.get().kind == prPush
  doAssert not remotePush.canLocalPushScan
  let imgPush = classifyPodmanPolicySubcommand(@["image", "push", "local/app:1", "evil.io/app:1"])
  doAssert imgPush.route.isSome() and imgPush.route.get().kind == prPush
  doAssert imgPush.canLocalPushScan

  # 16. Automatic BUILDPLATFORM / TARGETARCH build args evaluate cleanly.
  let platRoute = classifyPodmanArgs(@["build", "--platform", "linux/arm64", "."])
  let platCtx = newPodmanPolicyInvocation(
    platRoute.spec,
    "FROM --platform=$BUILDPLATFORM alpine:${TARGETARCH}\n",
    target = some(cpLinuxArm64),
  )
  let platSubj = platCtx.buildSubjects()
  assertEq(platSubj.subjects.len, 1)
  assertEq(platSubj.subjects[0].image.repo, "alpine")
  assertEq(platSubj.subjects[0].image.tag, "arm64")

proc testRound2ConsensusFixes() =
  # R2 #1: Policy-resolved digests persist onto BOTH root and non-root stages in marks
  #        even without bbRegistryDigest (e.g. default bppMissing / bbConfigId builds).
  var multiSpec = classifyPodmanArgs(@["build", "."]).spec
  multiSpec.containerfileText =
    "FROM golang:1.22 AS builder\n" &
    "RUN echo ok > /app\n" &
    "FROM alpine:3.20\n" &
    "COPY --from=builder /app /app\n"
  multiSpec.resolvedContainerfile = "/tmp/Containerfile"
  let builderDigest = "c".repeat(64)
  let rootDigest    = "d".repeat(64)
  multiSpec.pinnedBaseDigests = {
    "builder": @[builderDigest],
    "":        @[rootDigest],
  }.toTable()
  let multiDict = ChalkDict()
  let prevSub = subscribedKeys
  defer: subscribedKeys = prevSub
  subscribedKeys["DOCKER_BASE_IMAGES"] = true
  subscribedKeys["DOCKER_COPY_IMAGES"] = true
  populatePodmanMarkPolicyMetadata(multiSpec, nil, multiDict)
  let multiBases = unpack[ChalkDict](multiDict["DOCKER_BASE_IMAGES"])
  assertEq(unpack[TableRef[string, string]](multiBases["builder"])["digest"], builderDigest)
  assertEq(unpack[TableRef[string, string]](multiBases[""])["digest"], rootDigest)
  let roundTripMark = ChalkObj(extract: unpack[ChalkDict](parseJson(pack(multiDict).boxToJson()).nimJsonToBox()))
  let rtPush = pushInput(roundTripMark, "local/app:1")
  assertEq(rtPush.errors.len, 0)
  assertEq(rtPush.subjects.len, 2)
  doAssert builderDigest in rtPush.subjects[0].digests
  doAssert rootDigest in rtPush.subjects[1].digests

  # R2 #2: Unlisted value flags before -h, -h=false, -v=false, persistent flags
  #        between parent/child subcommands, and omitted global flags fail closed.
  for bypassArgs in [
    @["build", "--unsetenv", "-h", "."],
    @["build", "--logfile", "-h", "."],
    @["build", "--cdi-spec-dir", "-h", "."],
    @["push", "--sign-by-sigstore-param-file", "-h", "local/app:1", "evil.io/app:1"],
    @["-h=false", "build", "."],
    @["-v=false", "push", "img"],
    @["image", "--noout", "build", "."],
    @["image", "--log-level=error", "push", "local/app:1", "evil.io/app:1"],
    @["buildx", "--help=false", "build", "."],
    @["--tls-details", "/tmp/t", "build", "."],
    @["--trace", "build", "."],
  ]:
    let r = classifyPodmanArgs(bypassArgs)
    doAssert r.kind == prPassThrough and r.skip.isSome(), $bypassArgs
  # Genuine help forms remain quiet passthrough.
  doAssert classifyPodmanArgs(@["build", "--no-cache", "-h"]).skip.isNone()
  doAssert classifyPodmanArgs(@["image", "--help", "build"]).skip.isNone()
  # Subcommand unwrapping handles build --help=false and image --noout build.
  let subHelpFalse = classifyPodmanPolicySubcommand(@["build", "--help=false", "."])
  doAssert subHelpFalse.route.isSome() and subHelpFalse.route.get().kind == prInstrument
  let subImgNoout = classifyPodmanPolicySubcommand(@["image", "--noout", "build", "-q", "."])
  doAssert subImgNoout.route.isSome() and subImgNoout.route.get().kind == prInstrument
  doAssert subImgNoout.route.get().spec.quietOutput
  let subImgPush = classifyPodmanPolicySubcommand(@["image", "--log-level=error", "push", "local/app:1", "evil.io/app:1"])
  doAssert subImgPush.route.isSome() and subImgPush.route.get().kind == prPush
  doAssert subImgPush.canLocalPushScan

  # R2 #4: Positional remote build-context URLs redact credentials and query tokens.
  let remoteUrl = "https://user:s3cret@git.example/repo.git?token=canary"
  let remoteRoute = classifyPodmanArgs(@["build", remoteUrl])
  doAssert remoteRoute.kind == prPassThrough and remoteRoute.skip.isSome()
  let remoteReport = remoteRoute.reportArgs.join(" ")
  doAssert "s3cret" notin remoteReport, remoteReport
  doAssert "canary" notin remoteReport, remoteReport
  doAssert "https://git.example/repo.git" in remoteReport, remoteReport
  var trackedRaw = false
  for arg in remoteRoute.confidentialArgs:
    if arg.value == remoteUrl:
      trackedRaw = true
  doAssert trackedRaw

  # Post-11-25 Round-2 outliers:
  # 1. --sbom=<preset> without --sbom-scanner-image emits pullRefErrors.
  let presetRoute = classifyPodmanArgs(@["build", "--sbom=syft", "."])
  doAssert presetRoute.kind == prInstrument
  var presetInput = PolicyInput()
  presetInput.addPodmanSbomScannerRef(presetRoute.spec)
  assertEq(presetInput.pullRefs.len, 0)
  assertEq(presetInput.pullRefErrors.len, 1)
  doAssert "--sbom=syft" in presetInput.pullRefErrors[0].reason

  # 2. HTTP/Git named contexts remain nckLocal (not unresolved image errors).
  let gitCtxRoute = classifyPodmanArgs(@[
    "build", "--build-context", "git_ctx=https://github.com/acme/lib.git#main", ".",
  ])
  let gitCtx = newPodmanPolicyInvocation(
    gitCtxRoute.spec,
    "FROM alpine:3.20\nCOPY --from=git_ctx /a /a\n",
  )
  doAssert gitCtx.namedContext("git_ctx").get().kind == nckLocal
  assertEq(gitCtx.buildSubjects().errors.len, 0)
  assertEq(gitCtx.buildSubjects().repos(), @["from:alpine"])
  assertEq(gitCtx.formatCopyImages().len, 0)

  # 3. sanitizeContextRef preserves single-segment digest-pinned image refs.
  let digestRef = "docker-image://alpine@sha256:" & "a".repeat(64)
  assertEq(sanitizeContextRef(digestRef), digestRef)
  assertEq(
    sanitizeContextRef("container-image://user:pass@alpine@sha256:" & "a".repeat(64)),
    "container-image://alpine@sha256:" & "a".repeat(64),
  )

  # 4. --remote=false / -r=false keep canLocalPushScan = true.
  let remoteFalse = classifyPodmanPolicySubcommand(@[
    "--remote=false", "push", "local/app:1", "ghcr.io/allowed/app:1",
  ])
  doAssert remoteFalse.route.isSome() and remoteFalse.route.get().kind == prPush
  doAssert remoteFalse.canLocalPushScan
  let shortRemoteFalse = classifyPodmanPolicySubcommand(@[
    "-r=false", "push", "local/app:1", "ghcr.io/allowed/app:1",
  ])
  doAssert shortRemoteFalse.route.isSome() and shortRemoteFalse.canLocalPushScan
  let remoteTrue = classifyPodmanPolicySubcommand(@[
    "--remote=true", "push", "local/app:1", "ghcr.io/allowed/app:1",
  ])
  doAssert remoteTrue.route.isSome() and not remoteTrue.canLocalPushScan

proc testBuildahParityFixes() =
  # 1. --target truncates stages even with --skip-unused-stages=false for both
  #    buildSubjects(allStages = true) and formatBaseImages(allStages = true).
  let targetRoute = classifyPodmanArgs(@[
    "build", "--target", "release", "--skip-unused-stages=false", ".",
  ])
  doAssert targetRoute.kind == prInstrument
  let targetCtx = newPodmanPolicyInvocation(
    targetRoute.spec,
    "FROM busybox:1.36 AS helper\n" &
    "FROM alpine:3.20 AS release\n" &
    "FROM evil.io/debug:latest AS debug\n",
  )
  let targetSubj = targetCtx.buildSubjects(allStages = true)
  assertEq(targetSubj.repos(), @["from:busybox", "from:alpine"])
  let targetBases = targetCtx.formatBaseImages(allStages = true)
  assertEq(unpack[TableRef[string, string]](targetBases["helper"])["built"], "true")
  assertEq(unpack[TableRef[string, string]](targetBases["release"])["built"], "true")
  assertEq(unpack[TableRef[string, string]](targetBases["debug"])["built"], "false")

  # 2. Podman pull-ref collection excludes BuildKit # syntax= / BUILDKIT_SYNTAX
  #    frontends while preserving --cache-from and --sbom-scanner-image.
  let syntaxRoute = classifyPodmanArgs(@[
    "build",
    "--build-arg", "BUILDKIT_SYNTAX=docker.io/docker/dockerfile:1",
    "--cache-from", "internal.example/cache:1",
    "--sbom-scanner-image", "internal.example/syft:1",
    ".",
  ])
  doAssert syntaxRoute.kind == prInstrument
  let syntaxCtx = newPodmanPolicyInvocation(
    syntaxRoute.spec,
    "# syntax=docker/dockerfile:1\nFROM internal.example/app:1\n",
  )
  var podmanPulls = syntaxCtx.buildSubjects()
  podmanPulls.addPullRefs(syntaxCtx, includeSyntax = false)
  podmanPulls.addPodmanSbomScannerRef(syntaxRoute.spec)
  assertEq(podmanPulls.pullRepos(), @[
    "cache_from:internal.example/cache",
    "sbom_scanner:internal.example/syft",
  ])
  var dockerPulls = syntaxCtx.buildSubjects()
  dockerPulls.addPullRefs(syntaxCtx)
  assertEq(dockerPulls.pullRepos(), @[
    "syntax:docker.io/docker/dockerfile",
    "syntax:docker/dockerfile",
    "cache_from:internal.example/cache",
  ])

  # 3. --layers=false (and BUILDAH_LAYERS=false) suppresses --cache-from/--cache-to;
  #    --layers=true / bare --layers / default enables them; last flag wins.
  let prevBuildahLayers = getEnv("BUILDAH_LAYERS")
  defer:
    if prevBuildahLayers == "": delEnv("BUILDAH_LAYERS")
    else: putEnv("BUILDAH_LAYERS", prevBuildahLayers)
  delEnv("BUILDAH_LAYERS")

  let cacheOff = classifyPodmanArgs(@[
    "build", "--layers=false",
    "--cache-from", "evil.io/cache-in:1",
    "--cache-to", "evil.io/cache-out:1",
    ".",
  ])
  doAssert cacheOff.kind == prInstrument
  doAssert cacheOff.spec.layers == some(false)
  doAssert not cacheOff.spec.effectivePodmanLayers()
  let cacheOffCtx = newPodmanPolicyInvocation(cacheOff.spec, "FROM alpine:3.20\n")
  var cacheOffInput = cacheOffCtx.buildSubjects()
  cacheOffInput.addPullRefs(cacheOffCtx, includeSyntax = false)
  assertEq(cacheOffInput.pullRepos(), newSeq[string]())
  assertEq(cacheOffCtx.buildPushTargets(), newSeq[string]())

  let cacheOn = classifyPodmanArgs(@[
    "build", "--layers=false", "--layers=true",
    "--cache-from", "evil.io/cache-in:1",
    "--cache-to", "evil.io/cache-out:1",
    ".",
  ])
  doAssert cacheOn.kind == prInstrument
  doAssert cacheOn.spec.layers == some(true)
  doAssert cacheOn.spec.effectivePodmanLayers()
  let cacheOnCtx = newPodmanPolicyInvocation(cacheOn.spec, "FROM alpine:3.20\n")
  var cacheOnInput = cacheOnCtx.buildSubjects()
  cacheOnInput.addPullRefs(cacheOnCtx, includeSyntax = false)
  assertEq(cacheOnInput.pullRepos(), @["cache_from:evil.io/cache-in"])
  assertEq(cacheOnCtx.buildPushTargets(), @["evil.io/cache-out:1"])

  putEnv("BUILDAH_LAYERS", "false")
  let envOff = classifyPodmanArgs(@[
    "build", "--cache-from", "evil.io/cache-in:1", "--cache-to", "evil.io/cache-out:1", ".",
  ])
  doAssert not envOff.spec.effectivePodmanLayers()
  let envOffCtx = newPodmanPolicyInvocation(envOff.spec, "FROM alpine:3.20\n")
  assertEq(envOffCtx.foundCacheFrom, newSeq[string]())
  assertEq(envOffCtx.foundCacheTo, newSeq[string]())
  let cliOverrideOn = classifyPodmanArgs(@[
    "build", "--layers", "--cache-from", "evil.io/cache-in:1", ".",
  ])
  doAssert cliOverrideOn.spec.effectivePodmanLayers()
  # Whitespace around BUILDAH_LAYERS must NOT disable layers (matches Podman).
  for wsVal in [" false ", "false ", " 0", " 0 "]:
    putEnv("BUILDAH_LAYERS", wsVal)
    let wsRoute = classifyPodmanArgs(@[
      "build", "--cache-from", "evil.io/cache-in:1", "--cache-to", "evil.io/cache-out:1", ".",
    ])
    doAssert wsRoute.spec.effectivePodmanLayers(), wsVal
  delEnv("BUILDAH_LAYERS")

  # Cobra/pflag boolean values (0/1/f/F/t/T) on --layers and --skip-unused-stages.
  for falseFlag in ["--layers=0", "--layers=f", "--layers=F"]:
    let r = classifyPodmanArgs(@["build", falseFlag, "--cache-from", "evil.io/cache:1", "."])
    doAssert r.kind == prInstrument, falseFlag
    doAssert r.spec.layers == some(false), falseFlag
    doAssert not r.spec.effectivePodmanLayers(), falseFlag
  for trueFlag in ["--layers=1", "--layers=t", "--layers=T"]:
    let r = classifyPodmanArgs(@["build", trueFlag, "--cache-from", "evil.io/cache:1", "."])
    doAssert r.kind == prInstrument, trueFlag
    doAssert r.spec.layers == some(true), trueFlag
    doAssert r.spec.effectivePodmanLayers(), trueFlag
  let skipZero = classifyPodmanArgs(@["build", "--skip-unused-stages=0", "."])
  doAssert skipZero.kind == prInstrument and skipZero.spec.skipUnusedStages == some(false)
  let skipOne = classifyPodmanArgs(@["build", "--skip-unused-stages=1", "."])
  doAssert skipOne.kind == prInstrument and skipOne.spec.skipUnusedStages == some(true)

  # 4. Podman default authfile resolution order:
  #    --authfile > REGISTRY_AUTH_FILE > $XDG_RUNTIME_DIR/containers/auth.json >
  #    ${XDG_CONFIG_HOME:-$HOME/.config}/containers/auth.json > ~/.docker/config.json.
  let
    prevRegAuth  = getEnv("REGISTRY_AUTH_FILE")
    prevRuntime  = getEnv("XDG_RUNTIME_DIR")
    prevCfgHome  = getEnv("XDG_CONFIG_HOME")
    prevHome     = getEnv("HOME")
    prevDockerCf = getEnv("DOCKER_CONFIG")
    tmpDir       = createTempDir("chalk-podman-auth-", "")
  delEnv("DOCKER_CONFIG")
  defer:
    if prevDockerCf != "": putEnv("DOCKER_CONFIG", prevDockerCf)
    if prevRegAuth == "": delEnv("REGISTRY_AUTH_FILE") else: putEnv("REGISTRY_AUTH_FILE", prevRegAuth)
    if prevRuntime == "": delEnv("XDG_RUNTIME_DIR") else: putEnv("XDG_RUNTIME_DIR", prevRuntime)
    if prevCfgHome == "": delEnv("XDG_CONFIG_HOME") else: putEnv("XDG_CONFIG_HOME", prevCfgHome)
    if prevHome == "": delEnv("HOME") else: putEnv("HOME", prevHome)
    removeDir(tmpDir)

  let
    explicitAuth = tmpDir / "explicit.json"
    envAuth      = tmpDir / "env.json"
    runtimeDir   = tmpDir / "run"
    runtimeAuth  = runtimeDir / "containers" / "auth.json"
    cfgHomeDir   = tmpDir / "cfg"
    cfgHomeAuth  = cfgHomeDir / "containers" / "auth.json"
    homeDir      = tmpDir / "home"
    homeCfgAuth  = homeDir / ".config" / "containers" / "auth.json"
    dockerAuth   = homeDir / ".docker" / "config.json"
  createDir(runtimeDir / "containers")
  createDir(cfgHomeDir / "containers")
  createDir(homeDir / ".config" / "containers")
  createDir(homeDir / ".docker")
  writeFile(explicitAuth, """{"auths":{"reg.example":{"auth":"ZXhw"}}}""")
  writeFile(envAuth, """{"auths":{"reg.example":{"auth":"ZW52"}}}""")
  writeFile(runtimeAuth, """{"auths":{"reg.example":{"auth":"cnVu"}}}""")
  writeFile(cfgHomeAuth, """{"auths":{"reg.example":{"auth":"Y2Zn"}}}""")
  writeFile(homeCfgAuth, """{"auths":{"reg.example":{"auth":"aG9tZQ=="}}}""")
  writeFile(dockerAuth, """{"auths":{"reg.example":{"auth":"ZG9ja2Vy"}}}""")

  putEnv("REGISTRY_AUTH_FILE", envAuth)
  putEnv("XDG_RUNTIME_DIR", runtimeDir)
  putEnv("XDG_CONFIG_HOME", cfgHomeDir)
  putEnv("HOME", homeDir)
  assertEq(resolvePodmanAuthFiles(explicitAuth), @[explicitAuth])
  assertEq(resolvePodmanAuthFiles(""), @[envAuth])
  delEnv("REGISTRY_AUTH_FILE")
  assertEq(resolvePodmanAuthFiles(""), @[runtimeAuth, cfgHomeAuth, dockerAuth])
  assertEq(resolvePodmanAuthFile(""), runtimeAuth)
  removeFile(runtimeAuth)
  assertEq(resolvePodmanAuthFiles(""), @[cfgHomeAuth, dockerAuth])
  delEnv("XDG_CONFIG_HOME")
  assertEq(resolvePodmanAuthFiles(""), @[homeCfgAuth, dockerAuth])
  removeFile(homeCfgAuth)
  assertEq(resolvePodmanAuthFiles(""), @[dockerAuth])
  removeFile(dockerAuth)
  assertEq(resolvePodmanAuthFiles(""), newSeq[string]())
  assertEq(resolvePodmanAuthFile(""), "")

proc testDec7ReviewFixes() =
  # 1. Unknown mount fallback must keep the --target stage boundary.
  let unknownMountRoute = classifyPodmanArgs(@["build", "--target", "release", "."])
  doAssert unknownMountRoute.kind == prInstrument
  let unknownMountCtx = newPodmanPolicyInvocation(
    unknownMountRoute.spec,
    "FROM alpine:3.20 AS base\n" &
    "FROM base AS release\n" &
    "FROM evil.io/debug:1 AS debug\n",
  )
  unknownMountCtx.dfSections[1].unknownMount = true
  assertEq(unknownMountCtx.buildSubjects().repos(), @["from:alpine"])

  # 2. Store/connection global options disable local podman image inspect.
  for storeArgs in [
    @["--root", "/alt/store", "build", "."],
    @["--connection", "remote-prod", "build", "."],
    @["--transient-store", "build", "."],
    @["--remote", "build", "."],
  ]:
    let sub = classifyPodmanPolicySubcommand(storeArgs)
    doAssert sub.route.isSome() and sub.route.get().kind == prInstrument, $storeArgs
    doAssert not sub.canLocalPushScan, $storeArgs
  let nonStore = classifyPodmanPolicySubcommand(@["--log-level=error", "build", "."])
  doAssert nonStore.route.isSome() and nonStore.canLocalPushScan
  let transientOff = classifyPodmanPolicySubcommand(@["--transient-store=false", "build", "."])
  doAssert transientOff.route.isSome() and transientOff.canLocalPushScan

  let tmpDir = createTempDir("chalk-podman-dec7-", "")
  defer: removeDir(tmpDir)

  let
    inspectLog = tmpDir / "inspect.log"
    stubPodman = tmpDir / "podman"
  writeFile(stubPodman,
    "#!/bin/sh\necho \"$@\" >> \"" & inspectLog & "\"\n" &
    "printf '[{\"RepoDigests\":[\"docker.io/library/alpine@sha256:" & "e".repeat(64) & "\"]}]\\n'\n")
  inclFilePermissions(stubPodman, {fpUserExec})
  var storeSpec = classifyPodmanArgs(@["build", "."]).spec
  let storeCtx = newPodmanPolicyInvocation(storeSpec, "FROM alpine:3.20\n")
  storeCtx.pinPodmanBuildSectionBaseImages(storeSpec, stubPodman,
                                           canInspectLocalStore = false)
  doAssert not fileExists(inspectLog), "must not inspect default local store for alternate store"
  assertEq(storeCtx.dfSections[0].image.digest, "")

  # 3. Containerfile.in preprocessing files route through policy.on_error.
  let cfIn = tmpDir / "Containerfile.in"
  writeFile(cfIn, "#include \"base.inc\"\nFROM alpine:3.20\n")
  var inSpec = classifyPodmanArgs(@["build", "-f", cfIn, tmpDir]).spec
  var inFailed = false
  try:
    discard resolvePolicyContainerfile(inSpec)
  except ValueError:
    inFailed = "preprocessing (*.in)" in getCurrentExceptionMsg()
  doAssert inFailed, "expected *.in Containerfile to fail closed for policy.on_error"

  # 4. Implicit build context with `-f path/Containerfile` (omitted positional context).
  let subDir = tmpDir / "nested"
  createDir(subDir)
  let nestedCf = subDir / "Containerfile"
  writeFile(nestedCf, "FROM alpine:3.20\n")
  let implicitSub = classifyPodmanPolicySubcommand(@["build", "-f", nestedCf])
  doAssert implicitSub.route.isSome() and implicitSub.route.get().kind == prInstrument
  assertEq(implicitSub.route.get().spec.contextArg, subDir)
  assertEq(implicitSub.route.get().spec.containerfileArg, nestedCf)
  let resolvedImplicit = resolvePolicyContainerfile(implicitSub.route.get().spec)
  assertEq(resolvedImplicit.contextDir, subDir)
  assertEq(resolvedImplicit.containerfilePath, nestedCf)

  let bareImplicit = classifyPodmanPolicySubcommand(@["build", "-f", "Containerfile"])
  doAssert bareImplicit.route.isSome() and bareImplicit.route.get().kind == prInstrument
  assertEq(bareImplicit.route.get().spec.contextArg, ".")

  let remoteImplicit = classifyPodmanPolicySubcommand(@["build", "-f", "https://example.com/Containerfile"])
  doAssert remoteImplicit.route.isNone()

  # 5. Platform-verified local cached digest lookup (Buildah libimage parity).
  let
    amd64Stub = tmpDir / "podman-amd64"
    arm64V8Stub = tmpDir / "podman-arm64v8"
    noPlatStub = tmpDir / "podman-noplat"
    cachedDigest = "e".repeat(64)
  writeFile(amd64Stub,
    "#!/bin/sh\nprintf '[{\"Os\":\"linux\",\"Architecture\":\"amd64\",\"RepoDigests\":[\"docker.io/library/alpine@sha256:" &
    cachedDigest & "\"]}]\\n'\n")
  inclFilePermissions(amd64Stub, {fpUserExec})
  writeFile(arm64V8Stub,
    "#!/bin/sh\nprintf '[{\"Os\":\"linux\",\"Architecture\":\"arm64\",\"Variant\":\"v8\",\"RepoDigests\":[\"docker.io/library/alpine@sha256:" &
    cachedDigest & "\"]}]\\n'\n")
  inclFilePermissions(arm64V8Stub, {fpUserExec})
  writeFile(noPlatStub,
    "#!/bin/sh\nprintf '[{\"RepoDigests\":[\"docker.io/library/alpine@sha256:" &
    cachedDigest & "\"]}]\\n'\n")
  inclFilePermissions(noPlatStub, {fpUserExec})

  # Same platform -> accepts local cached digest.
  var matchSpec = classifyPodmanArgs(@["build", "--platform", "linux/amd64", "--pull=never", "."]).spec
  let matchCtx = newPodmanPolicyInvocation(matchSpec, "FROM alpine:3.20\n",
                                           target = some(cpLinuxAmd64))
  matchCtx.pinPodmanBuildSectionBaseImages(matchSpec, amd64Stub)
  assertEq(matchCtx.dfSections[0].image.digest, cachedDigest)

  # Variant normalization (linux/arm64/v8 == linux/arm64) -> accepts local cached digest.
  var v8Spec = classifyPodmanArgs(@["build", "--platform", "linux/arm64", "--pull=never", "."]).spec
  let v8Ctx = newPodmanPolicyInvocation(v8Spec, "FROM alpine:3.20\n",
                                        target = some(cpLinuxArm64))
  v8Ctx.pinPodmanBuildSectionBaseImages(v8Spec, arm64V8Stub)
  assertEq(v8Ctx.dfSections[0].image.digest, cachedDigest)

  # Different requested --platform (arm64 vs cached amd64) -> rejects cached digest.
  var mismatchSpec = classifyPodmanArgs(@["build", "--platform", "linux/arm64", "--pull=never", "."]).spec
  let mismatchCtx = newPodmanPolicyInvocation(mismatchSpec, "FROM alpine:3.20\n",
                                              target = some(cpLinuxArm64))
  mismatchCtx.pinPodmanBuildSectionBaseImages(mismatchSpec, amd64Stub)
  assertEq(mismatchCtx.dfSections[0].image.digest, "")

  # Different FROM --platform=linux/arm64 on amd64 build -> rejects cached amd64 digest.
  var stagePlatSpec = classifyPodmanArgs(@["build", "--platform", "linux/amd64", "--pull=never", "."]).spec
  let stagePlatCtx = newPodmanPolicyInvocation(
    stagePlatSpec,
    "FROM --platform=linux/arm64 alpine:3.20\n",
    target = some(cpLinuxAmd64),
  )
  stagePlatCtx.pinPodmanBuildSectionBaseImages(stagePlatSpec, amd64Stub)
  assertEq(stagePlatCtx.dfSections[0].image.digest, "")

  # Missing Os/Architecture in inspect output (no explicit platform) -> leaves digest unknown.
  var noPlatSpec = classifyPodmanArgs(@["build", "--pull=missing", "."]).spec
  let noPlatCtx = newPodmanPolicyInvocation(noPlatSpec, "FROM 127.0.0.1:1/alpine:3.20\n",
                                            target = some(cpLinuxAmd64))
  noPlatCtx.pinPodmanBuildSectionBaseImages(noPlatSpec, noPlatStub)
  assertEq(noPlatCtx.dfSections[0].image.digest, "")

  # 6. --build-arg TARGETPLATFORM sets the default target platform when --platform is omitted.
  var targetArgSpec = classifyPodmanArgs(@[
    "build", "--build-arg", "TARGETPLATFORM=linux/arm64", "--pull=never", ".",
  ]).spec
  let targetArgCtx = newPodmanPolicyInvocation(targetArgSpec, "FROM alpine:3.20\n")
  assertEq($targetArgCtx.platforms, @["linux/arm64"])
  targetArgCtx.pinPodmanBuildSectionBaseImages(targetArgSpec, amd64Stub)
  assertEq(targetArgCtx.dfSections[0].image.digest, "")
  targetArgCtx.pinPodmanBuildSectionBaseImages(targetArgSpec, arm64V8Stub)
  assertEq(targetArgCtx.dfSections[0].image.digest, cachedDigest)

  # Explicit --platform takes precedence over --build-arg TARGETPLATFORM.
  var platWinsSpec = classifyPodmanArgs(@[
    "build", "--platform", "linux/amd64",
    "--build-arg", "TARGETPLATFORM=linux/arm64", "--pull=never", ".",
  ]).spec
  let platWinsCtx = newPodmanPolicyInvocation(platWinsSpec, "FROM alpine:3.20\n")
  assertEq($platWinsCtx.platforms, @["linux/amd64"])

  let expandedCtx = newPodmanPolicyInvocation(
    platWinsSpec, "FROM --platform=$TARGETPLATFORM alpine:3.20\n")
  assertEq($expandedCtx.dfSections[0].platform, "linux/amd64")
  assertEq(platWinsSpec.buildArgs["TARGETPLATFORM"], "linux/arm64")

  # Podman inspect omits Variant. The offline lookup must return the inspected
  # ID for the requested platform before its RepoDigests can be used.
  let
    armStub = tmpDir / "podman-arm"
    imageId = "a".repeat(64)
  writeFile(armStub, """#!/bin/sh
case "$*" in
  'image inspect alpine:3.20 --format json')
    echo '[{"Os":"linux","Architecture":"arm","Id":"ID","RepoTags":["localhost/arm:3.20"],"RepoDigests":["alpine@sha256:DIGEST"]}]' ;;
  'pull --quiet --policy never --platform linux/arm/v6 docker://localhost/arm:3.20')
    echo ID ;;
  'pull --quiet --policy never --platform linux/arm/v7 docker://localhost/arm:3.20')
    echo OTHER ;;
  *) exit 1 ;;
esac
""".replace("ID", imageId).replace("DIGEST", cachedDigest).replace("OTHER", "f".repeat(64)))
  inclFilePermissions(armStub, {fpUserExec})
  for (variant, expected) in [("v6", cachedDigest), ("v7", ""), ("v5", "")]:
    var armSpec = classifyPodmanArgs(@["build", "--pull=never", "."]).spec
    let armCtx = newPodmanPolicyInvocation(
      armSpec, "FROM --platform=linux/arm/" & variant & " alpine:3.20\n")
    armCtx.pinPodmanBuildSectionBaseImages(armSpec, armStub)
    assertEq(armCtx.dfSections[0].image.digest, expected)

  # 7. Buildah PullPolicyNewer upgrade: explicit platform + --pull=missing must NOT
  #    accept a matching-arch cached digest without validating against the registry.
  let
    local127Stub = tmpDir / "podman-127-amd64"
  writeFile(local127Stub,
    "#!/bin/sh\nprintf '[{\"Os\":\"linux\",\"Architecture\":\"amd64\",\"RepoDigests\":[\"127.0.0.1:1/alpine@sha256:" &
    cachedDigest & "\"]}]\\n'\n")
  inclFilePermissions(local127Stub, {fpUserExec})

  # Plain --pull=missing (no explicit platform) uses cached local digest.
  var plainMissingSpec = classifyPodmanArgs(@["build", "--pull=missing", "."]).spec
  let plainMissingCtx = newPodmanPolicyInvocation(
    plainMissingSpec, "FROM 127.0.0.1:1/alpine:3.20\n", target = some(cpLinuxAmd64))
  plainMissingCtx.pinPodmanBuildSectionBaseImages(plainMissingSpec, local127Stub)
  assertEq(plainMissingCtx.dfSections[0].image.digest, cachedDigest)

  # Explicit --platform + --pull=missing upgrades to newer: unreachable registry leaves digest unknown.
  var explicitMissingSpec = classifyPodmanArgs(@[
    "build", "--platform", "linux/amd64", "--pull=missing", ".",
  ]).spec
  let explicitMissingCtx = newPodmanPolicyInvocation(
    explicitMissingSpec, "FROM 127.0.0.1:1/alpine:3.20\n")
  explicitMissingCtx.pinPodmanBuildSectionBaseImages(explicitMissingSpec, local127Stub)
  assertEq(explicitMissingCtx.dfSections[0].image.digest, "")

  # FROM --platform=... + --pull=missing also upgrades to newer.
  var fromPlatMissingSpec = classifyPodmanArgs(@["build", "--pull=missing", "."]).spec
  let fromPlatMissingCtx = newPodmanPolicyInvocation(
    fromPlatMissingSpec, "FROM --platform=linux/amd64 127.0.0.1:1/alpine:3.20\n")
  fromPlatMissingCtx.pinPodmanBuildSectionBaseImages(fromPlatMissingSpec, local127Stub)
  assertEq(fromPlatMissingCtx.dfSections[0].image.digest, "")

  # --build-arg TARGETPLATFORM + --pull=missing also upgrades to newer.
  var argMissingSpec = classifyPodmanArgs(@[
    "build", "--build-arg", "TARGETPLATFORM=linux/amd64", "--pull=missing", ".",
  ]).spec
  let argMissingCtx = newPodmanPolicyInvocation(
    argMissingSpec, "FROM 127.0.0.1:1/alpine:3.20\n")
  argMissingCtx.pinPodmanBuildSectionBaseImages(argMissingSpec, local127Stub)
  assertEq(argMissingCtx.dfSections[0].image.digest, "")

proc testDockerBareBuildArg() =
  const key = "CHALK_TEST_DUPLICATE_BUILD_ARG"
  let oldSetting = getEnv("DOCKER_BUILDKIT")
  let hadSetting = existsEnv("DOCKER_BUILDKIT")
  let hadKey = existsEnv(key)
  let oldKey = getEnv(key)
  defer:
    if hadSetting: putEnv("DOCKER_BUILDKIT", oldSetting) else: delEnv("DOCKER_BUILDKIT")
    if hadKey: putEnv(key, oldKey)
  delEnv(key)
  for setting in ["false", "F", "0"]:
    putEnv("DOCKER_BUILDKIT", setting)
    for name in ["build", "buildx.build"]:
      let ctx = DockerInvocation(cmd: DockerCmd.build, cmdName: name, processedArgs: @["."])
      ctx.processedFlags["build-arg"] = FlagSpec(kind: afMultiArg,
        strArrVal: {0: @[key & "=first", key]}.toOrderedTable())
      discard ctx.extractDockerCommand()
      if name == "build":
        doAssert key notin ctx.foundBuildArgs
      else:
        doAssert ctx.foundBuildArgs[key] == "first"

proc testPr825ReviewFollowups() =
  # 1. Unknown leading global flags stay quiet without policy; under policy the
  #    build or push behind them routes to policy.on_error.
  doAssert classifyPodmanArgs(@["--context", "default", "build", "."]).skip.isNone()
  for (args, op, flag) in [
    (@["--namespace", "run", "image", "push", "sample"], poPush, "--namespace"),
    (@["--context", "build", "push", "sample"], poPush, "--context"),
    (@["-Hremote", "--debug", "build", "."], poBuild, "-H"),
    (@["-DHhelp", "build", "."], poBuild, "-H"),
    (@["--network-backend=netavark", "--log-level=debug", "build", "."], poBuild,
     "--network-backend"),
    (@["--log-level=debug", "--unknown-bool", "image", "push", "x"], poPush, "--unknown-bool"),
    (@["image", "--unknown-bool", "build", "."], poBuild, "--unknown-bool"),
    (@["-H", "tcp://remote", "buildx", "build", "."], poBuild, "-H"),
  ]:
    let route = classifyPodmanArgs(args, stepOverUnknownGlobals = true)
    doAssert route.kind == prPassThrough and route.skip.isSome(), $args
    assertEq(route.skip.get().operation, op)
    assertEq(route.skip.get().reason.kind, psrUnsupportedFlag)
    assertEq(string(route.skip.get().reason.flag.get()), flag)
    # Unsupported globals still route recognized operations through on_error.
    doAssert classifyPodmanPolicySubcommand(args).route.isNone(), $args
  for args in [
    @["--unknown-bool", "run", "--name", "build", "alpine"],
    @["--namespace", "build", "ps"],
    @["--registries-conf", "push", "version"],
    @["--unknown", "value", "ps"],
    @["--unknown", "value", "other", "build", "."],
    @["--context", "default", "build", "--help"],
    @["-Dh", "build", "."],
    @["-rh", "build", "."],
    @["-Dv", "build", "."],
  ]:
    doAssert classifyPodmanArgs(args, stepOverUnknownGlobals = true).skip.isNone(), $args

  for args in [
    @["--context", "default", "build", "."], @["--context=default", "build", "."],
    @["--debug", "build", "."], @["-D", "build", "."],
    @["-Dh=false", "build", "."], @["-Dh", "build", "--help=false", "."],
  ]:
    let sub = classifyPodmanPolicySubcommand(args)
    doAssert sub.route.isSome() and sub.route.get().kind == prInstrument, $args
    doAssert sub.canLocalPushScan, $args
  for args in [@["-Dch", "push", "sample"], @["-Dc", "run", "push", "sample"]]:
    let sub = classifyPodmanPolicySubcommand(args)
    doAssert sub.route.isSome() and sub.route.get().kind == prPush, $args
    doAssert not sub.canLocalPushScan, $args

  # 2. ENV and COPY may use the base image's environment; image selection may not.
  putEnv("CHALK_PR825_HOST", "/host")
  defer: delEnv("CHALK_PR825_HOST")
  for text in [
    "FROM python:3.12\nENV PATH=/opt/venv/bin:$PATH\nCMD [\"app\"]\n",
    "FROM python:3.12\nENV PATH /opt/venv/bin:$PATH\nENV PATH=/a:$PATH B=${HOME:-/root}\n" &
      "COPY . $HOME/app\nCMD [\"app\"]\n",
  ]:
    let parsed = getFinalExecConfig(text)
    assertEq(parsed.errors, newSeq[string]())
    doAssert parsed.config.isSome()
  # Malformed substitutions are still rejected inside ENV.
  doAssert getFinalExecConfig(
    "FROM scratch\nENV TOKEN=${secret-value\nCMD [\"/ok\"]\n").errors.len > 0
  let knownCtx = newPodmanPolicyInvocation(
    classifyPodmanArgs(@["build", "."]).spec,
    "FROM python:3.12\nENV SRC=evil/img:1\nCOPY --from=$SRC /x /x\n")
  assertEq(knownCtx.buildSubjects().repos(), @["from:python", "copy_from:evil/img"])

  # 3. An unset bare --build-arg drops an earlier value (ARG default applies).
  delEnv("CHALK_PR825_BASE")
  let unsetArg = classifyPodmanArgs(@[
    "build", "--build-arg", "CHALK_PR825_BASE=approved/img:1",
    "--build-arg", "CHALK_PR825_BASE", ".",
  ])
  doAssert unsetArg.kind == prInstrument
  doAssert "CHALK_PR825_BASE" notin unsetArg.spec.buildArgs
  let unsetCtx = newPodmanPolicyInvocation(unsetArg.spec,
    "ARG CHALK_PR825_BASE=evil/img:1\nFROM $CHALK_PR825_BASE\n")
  assertEq(unsetCtx.buildSubjects().repos(), @["from:evil/img"])
  putEnv("CHALK_PR825_BASE", "env/img:2")
  defer: delEnv("CHALK_PR825_BASE")
  let envArg = classifyPodmanArgs(@[
    "build", "--build-arg", "CHALK_PR825_BASE=approved/img:1",
    "--build-arg", "CHALK_PR825_BASE", ".",
  ])
  assertEq(envArg.spec.buildArgs["CHALK_PR825_BASE"], "env/img:2")

  # 4. Every same-repository RepoDigest reaches the FROM subject, so a digest
  #    rule may name either the manifest list or the platform manifest.
  let
    tmpDir     = createTempDir("chalk-podman-pr825-", "")
    multiStub  = tmpDir / "podman-multi"
    otherDig   = "3".repeat(64)
    instDig    = "2".repeat(64)
    listDig    = "1".repeat(64)
  defer: removeDir(tmpDir)
  writeFile(multiStub,
    "#!/bin/sh\nprintf '[{\"Os\":\"linux\",\"Architecture\":\"amd64\",\"RepoDigests\":[" &
    "\"docker.io/other/img@sha256:" & otherDig & "\"," &
    "\"docker.io/library/alpine@sha256:" & instDig & "\"," &
    "\"docker.io/library/alpine@sha256:" & listDig & "\"]}]\\n'\n")
  inclFilePermissions(multiStub, {fpUserExec})
  var multiSpec = classifyPodmanArgs(@["build", "--platform", "linux/amd64", "--pull=never", "."]).spec
  let multiCtx = newPodmanPolicyInvocation(multiSpec, "FROM alpine:3.20\n",
                                           target = some(cpLinuxAmd64))
  multiCtx.pinPodmanBuildSectionBaseImages(multiSpec, multiStub)
  assertEq(multiCtx.dfSections[0].image.digest, instDig)
  assertEq(multiCtx.dfSections[0].altDigests, @[listDig])
  let subject = multiCtx.buildSubjects().subjects[0]
  assertEq(subject.digests, @[instDig, listDig])
  multiSpec.containerfileText = "FROM alpine:3.20\n"
  let prevSubscriptions = subscribedKeys
  defer: subscribedKeys = prevSubscriptions
  subscribedKeys["DOCKER_BASE_IMAGES"] = true
  let mark = ChalkDict()
  populatePodmanMarkPolicyMetadata(multiSpec, nil, mark)
  let encoded = parseJson(pack(mark).boxToJson()).nimJsonToBox()
  let pushed = pushInput(ChalkObj(extract: unpack[ChalkDict](encoded)), "local/app:1")
  assertEq(pushed.errors.len, 0)
  assertEq(pushed.subjects.len, 1)
  assertEq(pushed.subjects[0].digests, subject.digests)
  for approved in [instDig, listDig]:
    let allowed: seq[AllowedImage] = @[(kind: "digest", value: "sha256:" & approved)]
    assertEq(subject.image.checkImage(subject.digests, allowed).result, mrAllowed)
    assertEq(pushed.subjects[0].image.checkImage(pushed.subjects[0].digests, allowed).result,
             mrAllowed)

  # 5. Podman falls back to Docker's config after its own auth files.
  let
    prevHome   = getEnv("HOME")
    prevDocker = getEnv("DOCKER_CONFIG")
    prevXdg    = getEnv("XDG_CONFIG_HOME")
    prevRun    = getEnv("XDG_RUNTIME_DIR")
    prevReg    = getEnv("REGISTRY_AUTH_FILE")
    homeDir    = tmpDir / "home"
    dockerAuth = homeDir / ".docker" / "config.json"
    legacyAuth = homeDir / ".dockercfg"
    altDocker  = tmpDir / "docker-alt"
  defer:
    for (name, value) in [("HOME", prevHome), ("DOCKER_CONFIG", prevDocker),
                          ("XDG_CONFIG_HOME", prevXdg), ("XDG_RUNTIME_DIR", prevRun),
                          ("REGISTRY_AUTH_FILE", prevReg)]:
      if value == "": delEnv(name) else: putEnv(name, value)
  createDir(homeDir / ".docker")
  createDir(altDocker)
  writeFile(dockerAuth, """{"auths":{"reg.example":{"auth":"ZG9ja2Vy"}}}""")
  writeFile(legacyAuth, """{"reg.example":{"auth":"bGVnYWN5"}}""")
  writeFile(altDocker / "config.json", """{"auths":{"reg.example":{"auth":"YWx0"}}}""")
  for name in ["DOCKER_CONFIG", "XDG_CONFIG_HOME", "REGISTRY_AUTH_FILE"]:
    delEnv(name)
  putEnv("XDG_RUNTIME_DIR", tmpDir / "no-runtime")
  putEnv("HOME", homeDir)
  assertEq(resolvePodmanAuthFiles(""), @[dockerAuth, legacyAuth])
  putEnv("DOCKER_CONFIG", homeDir / ".docker")
  for prefix in [@["--config", altDocker], @["--config=old", "--config=" & altDocker]]:
    let parsed = classifyPodmanPolicySubcommand(prefix & @["image", "build", "."])
    let spec = parsed.route.get().spec
    assertEq(resolvePodmanAuthFiles(spec.authfile, spec.dockerConfig),
             @[altDocker / "config.json", legacyAuth])
    assertEq(resolvePodmanAuthFiles("explicit-auth.json", spec.dockerConfig), @["explicit-auth.json"])
  putEnv("DOCKER_CONFIG", altDocker)
  assertEq(resolvePodmanAuthFiles(""), @[altDocker / "config.json", legacyAuth])
  assertEq(resolvePodmanAuthFiles(tmpDir / "explicit.json"), @[tmpDir / "explicit.json"])

  # 6. --squash and --squash-all (without --layers) turn layers off.
  let prevLayers = getEnv("BUILDAH_LAYERS")
  delEnv("BUILDAH_LAYERS")
  defer:
    if prevLayers != "": putEnv("BUILDAH_LAYERS", prevLayers)
  for (args, layers) in [
    (@["build", "--squash", "."], false),
    (@["build", "--squash", "--layers", "."], false),
    (@["build", "--squash-all", "."], false),
    (@["build", "--squash-all", "--layers", "."], true),
    (@["build", "--squash=false", "."], true),
    (@["build", "."], true),
  ]:
    assertEq(classifyPodmanArgs(args).spec.effectivePodmanLayers(), layers)
  # Podman's useLayers() only treats "false" and "0" as off, unlike pflag.
  putEnv("BUILDAH_LAYERS", "f")
  doAssert classifyPodmanArgs(@["build", "."]).spec.effectivePodmanLayers()
  delEnv("BUILDAH_LAYERS")

  # 7. Buildah clones github.com/ contexts even when a local path matches.
  let ghContext = classifyPodmanArgs(@["build", "github.com/acme/app"])
  doAssert ghContext.skip.isSome()
  assertEq(ghContext.skip.get().reason.kind, psrNonLocalContext)
  doAssert classifyPodmanPolicySubcommand(
    @["build", "-f", "github.com/acme/app/Containerfile"]).route.isNone()

  # 8. --module may switch Podman to a remote engine or another store.
  let moduleSub = classifyPodmanPolicySubcommand(@["--module", "remote.conf", "build", "."])
  doAssert moduleSub.route.isSome() and not moduleSub.canLocalPushScan

testDockerBareBuildArg()
testPr825ReviewFollowups()
testCmdlinePolicyFieldsAndRedaction()
testItem1RefusedMetadataAndOnError()
testSharedSubjectExtractionAndStageReachability()
testItem2MarkMetadataAndPushParity()
testReviewRegressionFixes()
testRound2ConsensusFixes()
testBuildahParityFixes()
testDec7ReviewFixes()
