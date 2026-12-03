import std/[options, os, strutils, tables]
import ../../src/chalkjson
import ../../src/types
import ../../src/docker/[dockerfile, ids, policy_subjects]
import ../../src/policy/[api, engine]
import ../../src/podman/[cmdline, notice, policy, report, types as podman_types]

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

testCmdlinePolicyFieldsAndRedaction()
testItem1RefusedMetadataAndOnError()
testSharedSubjectExtractionAndStageReachability()
testItem2MarkMetadataAndPushParity()
