import std/[strutils, tables]
import ../../src/types
import ../../src/chalkjson
import ../../src/policy/api
import ../../src/docker/policy_subjects
import ../../src/docker/dockerfile

proc invocation(dockerfile: string, contexts: openArray[(string, string)] = [],
                target = ""): DockerInvocation =
  result = DockerInvocation(cmd: DockerCmd.build,
                            inDockerFile: dockerfile,
                            foundTarget: target,
                            foundLabels: newOrderedTable[string, string](),
                            dfDirectives: newOrderedTable[string, string](),
                            foundExtraContexts: newOrderedTable[string, string]())
  for (k, v) in contexts:
    result.foundExtraContexts[k] = v
  result.evalAndExtractDockerfile(initTable[string, string]())

proc repos(input: PolicyInput): seq[string] =
  for s in input.subjects:
    result.add(s.source & ":" & s.image.repo)

proc testStageIndex() =
  doAssert isDockerStageIndex("0", 2)
  doAssert isDockerStageIndex("0001", 2)
  doAssert not isDockerStageIndex("2", 2)
  doAssert not isDockerStageIndex("999999999999999999999999999999", 2)
  doAssert not isDockerStageIndex("1a", 2)
  doAssert not isDockerStageIndex("", 2)
  doAssert not isDockerStageIndex("0", 0)

proc testContextKeysAreNormalized() =
  # BuildKit looks contexts up by familiar name without :latest, so every
  # spelling of alpine resolves to the "alpine" context
  for spelling in ["alpine", "alpine:latest", "docker.io/library/alpine",
                   "registry-1.docker.io/library/alpine:latest"]:
    let ctx = invocation("FROM " & spelling & "\nCOPY --from=" & spelling & " /a /a\n",
                         {"alpine": "docker-image://evil:1"})
    doAssert ctx.buildSubjects().repos() == @["from:evil", "copy_from:evil"], spelling
  # a :latest key is never looked up by BuildKit, so the registry image is used
  doAssert invocation("FROM alpine\n", {"alpine:latest": "docker-image://evil:1"})
    .buildSubjects().repos() == @["from:alpine"]
  # non-latest tags are part of the key
  doAssert invocation("FROM alpine:3\n", {"alpine": "docker-image://evil:1"})
    .buildSubjects().repos() == @["from:alpine"]
  doAssert invocation("FROM alpine:3\n", {"alpine:3": "docker-image://evil:1"})
    .buildSubjects().repos() == @["from:evil"]
  doAssert invocation("FROM alpine\n", {"alpine::linux/amd64": "docker-image://evil:1"})
    .buildSubjects().repos() == @["from:evil"]
  doAssert invocation("FROM scratch\n", {"scratch": "docker-image://evil:1"})
    .buildSubjects().repos().len == 0

proc testForwardStageNameIsExternal() =
  # Docker resolves FROM only against earlier stages
  let ctx = invocation("FROM evil\nRUN true\nFROM alpine AS evil\n")
  doAssert ctx.buildSubjects(allStages = true).repos() == @["from:evil", "from:alpine"]
  doAssert ctx.dfSections[0].parent == nil
  let chained = invocation("FROM alpine AS Base\nFROM base\n")
  doAssert chained.dfSections[1].parent == chained.dfSections[0]
  doAssert chained.buildSubjects().repos() == @["from:alpine"]
  let mixedCase = invocation("FROM alpine AS base\nFROM Base\n")
  doAssert mixedCase.dfSections[1].parent == mixedCase.dfSections[0]
  doAssert mixedCase.buildSubjects().repos() == @["from:alpine"]
  # used to loop forever following aliases
  let cyclic = invocation("FROM b AS a\nFROM a AS b\n")
  doAssert cyclic.getBaseDockerSection().image.repo == "b"

proc testOnlyBuiltStagesAreChecked() =
  let unused = invocation("FROM busybox AS debug\nFROM alpine AS prod\n")
  doAssert unused.buildSubjects().repos() == @["from:alpine"]
  # the legacy builder builds every stage
  doAssert unused.buildSubjects(allStages = true).repos() == @["from:busybox", "from:alpine"]
  unused.foundTarget = "debug"
  doAssert unused.buildSubjects().repos() == @["from:busybox"]
  # even with allStages, stages after --target are never built
  doAssert unused.buildSubjects(allStages = true).repos() == @["from:busybox"]
  # stages reached through COPY --from, by name or index, and RUN --mount=from
  for line in ["COPY --from=tools /a /a", "COPY --from=0 /a /a",
               "RUN --mount=type=bind,from=tools,target=/t true",
               "RUN --network=none --mount=from=tools true",
               "RUN --mount=type=cache,target=/c --mount=from=\"tools\" true",
               "RUN --mount=from=${TOOLS} true"]:
    let ctx = invocation("ARG TOOLS=tools\nFROM busybox AS tools\nFROM alpine AS unused\n" &
                         "FROM alpine\nARG TOOLS\n" & line & "\n")
    doAssert ctx.buildSubjects().repos() == @["from:busybox", "from:alpine"], line
  # a mount that cannot be evaluated could reference any stage
  let unknown = invocation("FROM busybox AS tools\nFROM alpine\nRUN --mount=from=${UNSET} true\n")
  doAssert unknown.buildSubjects().repos() == @["from:busybox", "from:alpine"]
  doAssert unknown.buildSubjects().errors.len == 1
  # a stage replaced by a context builds none of its own dependencies
  let replaced = invocation("FROM busybox AS tools\nFROM alpine AS base\nCOPY --from=tools /a /a\n" &
                            "FROM base\n", {"base": "docker-image://alpine:3"})
  doAssert replaced.buildSubjects().repos() == @["from:alpine"]

proc testStageOverriddenByContext() =
  let ctx = invocation("FROM alpine AS base\nFROM base\nCOPY --from=base /a /a\n",
                       {"base": "docker-image://evil:1"})
  doAssert ctx.buildSubjects().repos() == @["from:evil"]

proc testUnresolvedContextsDoNotRaise() =
  for value in ["oci-layout:///tmp/oci", "docker-image://"]:
    let ctx = invocation("FROM x\nCOPY --from=y /a /a\n", {"x": value, "y": value})
    doAssert ctx.namedContext("x").get().kind == nckUnresolved
    let input = ctx.buildSubjects()
    doAssert input.subjects.len == 0 and input.errors.len == 2
    # mark metadata is collected outside the policy error boundary
    let bases = ctx.formatBaseImages()
    let copies = ctx.formatCopyImages()
    doAssert unpack[TableRef[string, string]](bases[""])["uri"] == ""
    doAssert unpack[string](unpack[seq[ChalkDict]](copies[""])[0]["named_context"]) == value
  let local = invocation("FROM x\nCOPY --from=files /a /a\n",
                         {"x": "/tmp/dir", "files": "/tmp/files"})
  doAssert local.buildSubjects().subjects.len == 0
  doAssert local.buildSubjects().errors.len == 0
  doAssert local.formatCopyImages().len == 0

proc testMountedImages() =
  # an external image mounted by RUN is pulled like COPY --from
  let ctx = invocation("FROM alpine\nRUN --mount=type=bind,from=evil/tools,target=/t true\n" &
                       "RUN --mount=from=external true\nRUN --mount=from=files true\n",
                       {"external": "docker-image://busybox:1", "files": "/tmp/files"})
  doAssert ctx.buildSubjects().repos() == @["from:alpine", "mount_from:evil/tools",
                                            "mount_from:busybox"], $ctx.buildSubjects().repos()
  let copies = unpack[seq[ChalkDict]](ctx.formatCopyImages()[""])
  doAssert copies.len == 2
  doAssert unpack[bool](copies[0]["mount"]) and "src" notin copies[0]
  # unknown mount fallback stops at the selected --target stage boundary
  let targetCtx = invocation(
    "FROM busybox AS pre\n" &
    "FROM alpine AS release\n" &
    "RUN --mount=type=bind,from=${DYN},target=/t true\n" &
    "FROM evil/debug:1 AS debug\n",
    target = "release",
  )
  doAssert targetCtx.buildSubjects().repos() == @["from:busybox", "from:alpine"],
    $targetCtx.buildSubjects().repos()

proc extracted(data: string): ChalkObj =
  ChalkObj(extract: unpack[ChalkDict](parseJson(data).nimJsonToBox()))

proc mark(ctx: DockerInvocation): ChalkObj =
  ## round trip through JSON like a mark read back on push
  let data = ChalkDict()
  data["DOCKER_BASE_IMAGES"] = pack(ctx.formatBaseImages())
  data["DOCKER_COPY_IMAGES"] = pack(ctx.formatCopyImages())
  var contexts = newTable[string, string]()
  for k, v in ctx.foundExtraContexts:
    contexts[k] = v
  data["DOCKER_ADDITIONAL_CONTEXTS"] = pack(contexts)
  extracted(pack(data).boxToJson())

proc testMountSourceScope() =
  for mount in ["type=cache,target=/go/pkg/mod", "type=cache,target=$HOME/.cache",
                "type=cache,target=${GOPATH}/pkg/mod",
                "type=secret,id=npmrc,target=$HOME/.npmrc", "type=secret,id=$SECRET_ID",
                "type=bind,source=$HOME,dst=$TARGET", "from=", "from=$EMPTY"]:
    let ctx = invocation("FROM busybox AS unused\nFROM golang:1.23\nARG EMPTY=\nRUN --mount=" &
                         mount & " true\n")
    for input in [ctx.buildSubjects(), ctx.mark().pushInput("test")]:
      doAssert input.errors.len == 0 and input.repos() == @["from:golang"], mount
  let known = invocation("FROM golang AS parent\nARG TOOLS=busybox\nFROM parent\n" &
                         "RUN --mount=target=\"$HOME/a b\",from=$TOOLS true\n" &
                         "RUN --mount=type=cache,target=/tmp true --mount=from=ignored\n")
  for input in [known.buildSubjects(), known.mark().pushInput("test")]:
    doAssert input.errors.len == 0 and "mount_from:busybox" in input.repos()
    doAssert "mount_from:ignored" notin input.repos()
  let stage = invocation("FROM busybox AS tools\nFROM nginx AS unused\nFROM alpine\n" &
                         "RUN --mount=target=$HOME,from=tools true\n")
  for input in [stage.buildSubjects(), stage.mark().pushInput("test")]:
    doAssert input.errors.len == 0 and input.repos() == @["from:busybox", "from:alpine"]
  for source in ["$TOOLS", "tools:${TOOLS}", "${BASE_TOOLS:-busybox}", "${BROKEN",
                 "${BROKEN,other}"]:
    let ctx = invocation("FROM alpine AS release\nENV TOOLS=$BASE_TOOLS\n" &
                         "RUN --mount=from=" & source & ",target=$HOME/bin --mount=from=nginx true\n" &
                         "ENV TOOLS=busybox\nFROM scratch AS later\n", target = "release")
    for input in [ctx.buildSubjects(), ctx.mark().pushInput("test")]:
      doAssert input.errors.len == 1, source
      doAssert input.errors[0].reason == "cannot determine the source of a RUN --mount in stage: release", source
      doAssert input.repos() == @["from:alpine", "mount_from:nginx"], source
  let replaced = invocation("FROM alpine AS base\nRUN --mount=from=$TOOLS true\nFROM base\n",
                            {"base": "docker-image://busybox:1"})
  let unbuilt = invocation("FROM alpine AS base\nRUN --mount=from=$TOOLS true\nFROM busybox\n")
  let later = invocation("FROM busybox AS prod\nFROM alpine\nRUN --mount=from=$TOOLS true\n",
                         target = "prod")
  for ctx in [replaced, unbuilt, later]:
    for input in [ctx.buildSubjects(), ctx.mark().pushInput("test")]:
      doAssert input.errors.len == 0 and input.subjects.len > 0
      for subject in input.subjects:
        doAssert subject.source == "from" and subject.image.repo == "busybox"

proc testCopySourceScope() =
  for source in ["$TOOLS", "example.test/tools:${TOOLS}", "${BASE_TOOLS:-busybox}"]:
    let ctx = invocation("FROM alpine AS parent\nENV TOOLS=$INHERITED\n" &
                         "FROM parent AS release\nCOPY --from=" & source & " /a /a\n" &
                         "ENV TOOLS=busybox\nFROM scratch AS later\n", target = "release")
    for input in [ctx.buildSubjects(), ctx.mark().pushInput("test")]:
      doAssert input.errors.len == 1 and "COPY --from" in input.errors[0].reason
      for subject in input.subjects:
        doAssert subject.source != "copy_from"
  let known = invocation("FROM alpine AS parent\nENV TOOLS=busybox\n" &
                         "FROM parent\nCOPY --from=$TOOLS /a /a\nENV TOOLS=nginx\n")
  doAssert known.buildSubjects().repos() == @["from:alpine", "copy_from:busybox"]
  let separate = invocation("FROM alpine AS unused\nENV TOOLS=busybox\n" &
                            "FROM alpine\nCOPY --from=$TOOLS /a /a\n")
  doAssert separate.buildSubjects().errors.len == 1
  let replaced = invocation("FROM alpine AS tools\nCOPY --from=$TOOLS /a /a\nFROM tools\n",
                            {"tools": "docker-image://busybox:1"})
  doAssert replaced.buildSubjects().errors.len == 0
  doAssert replaced.mark().pushInput("test").errors.len == 0

proc testPushMatchesBuild() =
  # base stage replaced by a context, then copied from by index and by name
  let ctx = invocation("FROM base AS one\nFROM alpine\nCOPY --from=0 /a /a\nCOPY --from=one /b /b\n" &
                       "COPY --from=nginx /c /c\n",
                       {"base": "docker-image://allowed:1"})
  doAssert ctx.buildSubjects().repos() == @["from:allowed", "from:alpine", "copy_from:nginx"]
  let input = ctx.mark().pushInput("test")
  doAssert input.errors.len == 0, $input.errors
  doAssert input.repos() == @["from:allowed", "from:alpine", "copy_from:nginx"], $input.repos()

proc testPushChecksMountedImages() =
  let ctx = invocation("FROM busybox AS tools\nFROM alpine\n" &
                       "RUN --mount=from=tools --mount=from=nginx true\n")
  doAssert ctx.buildSubjects().repos() == @["from:busybox", "from:alpine", "mount_from:nginx"]
  let input = ctx.mark().pushInput("test")
  doAssert input.errors.len == 0, $input.errors
  doAssert input.repos() == @["from:busybox", "from:alpine", "mount_from:nginx"], $input.repos()

proc testPushSkipsUnbuiltStages() =
  let ctx = invocation("FROM busybox AS debug\nCOPY --from=nginx /a /a\nFROM alpine AS prod\n")
  let input = ctx.mark().pushInput("test")
  doAssert input.errors.len == 0, $input.errors
  doAssert input.repos() == @["from:alpine"], $input.repos()
  # marks recorded by the legacy builder list every stage as built
  let data = ChalkDict()
  data["DOCKER_BASE_IMAGES"] = pack(ctx.formatBaseImages(allStages = true))
  doAssert extracted(pack(data).boxToJson()).pushInput("test").repos() == @["from:busybox", "from:alpine"]

proc testPushUnresolvedContext() =
  let ctx = invocation("FROM x\n", {"x": "oci-layout:///tmp/oci"})
  let input = ctx.mark().pushInput("test")
  doAssert input.subjects.len == 0
  doAssert input.errors.len == 1 and "named context" in input.errors[0].reason
  doAssert input.errors[0].image == "test"

proc testPushMetadata() =
  # legacy marks: no from_stage, stage copies identified by name or index
  let legacy = extracted("""{
    "DOCKER_BASE_IMAGES":{"base":{"uri":"scratch","named_contexts":"resolved"}},
    "DOCKER_COPY_IMAGES":{"base":[
      {"from":"base","uri":"busybox:latest","named_context":"docker-image://busybox:latest"},
      {"from":"0","uri":"scratch"}
    ]},
    "DOCKER_ADDITIONAL_CONTEXTS":{"base":"docker-image://busybox:latest"}
  }""")
  let input = legacy.pushInput("test")
  doAssert input.errors.len == 0
  doAssert input.subjects.len == 1 and input.subjects[0].image.repo == "busybox"
  for data in [
    """{"DOCKER_BASE_IMAGES":[]} """,
    """{"DOCKER_BASE_IMAGES":{}}""",
    """{"DOCKER_BASE_IMAGES":{"base":"invalid"}}""",
    """{"DOCKER_BASE_IMAGES":{"base":{"uri":123}}}""",
    """{"DOCKER_BASE_IMAGES":{"base":{"uri":"alpine","digest":[]}}}""",
    """{"DOCKER_BASE_IMAGES":{"base":{"uri":"scratch"}},"DOCKER_COPY_IMAGES":{"base":"bad"}}""",
    """{"DOCKER_BASE_IMAGES":{"base":{"uri":"scratch"}},"DOCKER_COPY_IMAGES":{"base":[{"from":"x","uri":"busybox","from_stage":"true"}]}}""",
    """{"DOCKER_BASE_IMAGES":{"base":{"uri":"scratch"}},"DOCKER_ADDITIONAL_CONTEXTS":{"external":"docker-image://busybox"}}""",
  ]:
    let bad = extracted(data).pushInput("test")
    doAssert bad.errors.len == 1 and bad.errors[0].kind == "error", data
  doAssert pushInput(nil, "test").errors.len == 1

testStageIndex()
testContextKeysAreNormalized()
testForwardStageNameIsExternal()
testOnlyBuiltStagesAreChecked()
testStageOverriddenByContext()
testUnresolvedContextsDoNotRaise()
testMountedImages()
testMountSourceScope()
testCopySourceScope()
testPushMatchesBuild()
testPushChecksMountedImages()
testPushSkipsUnbuiltStages()
testPushUnresolvedContext()
testPushMetadata()
