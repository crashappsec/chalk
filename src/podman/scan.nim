##
## Copyright (c) 2026, Crash Override, Inc.
##
## This file is part of Chalk
## (see https://crashoverride.com/docs/chalk)
##

## Recovering a chalk mark from an existing podman image.
##
## The docker path does this through scanImage (src/docker/scan.nim), which
## leans on collectImage/extractImage and ultimately on `docker create` +
## `docker cp`, plus registry manifest fetching. None of that is reusable, so
## this is the podman equivalent of the local-image half: create a container
## without starting it, copy /chalk.json out, discard the container.

import std/[
  strutils,
]
import ".."/[
  chalkjson,
  plugin_api,
  run_management,
  types,
  utils/files,
  utils/json,
  utils/sets,
]
import "./image"
import "./guard"
import "../docker"/[
  ids,
  manifest,
]
import "./run"
import "./types" as podman_types

const
  podmanCreatePlaceholderCommand* = "true"
    ## `podman create` rejects an image without CMD or ENTRYPOINT unless a
    ## command is given. The container is never started, so it never runs.

const nonRegistryPushTransports = [
  "containers-storage:",
  "dir:",
  "docker-archive:",
  "docker-daemon:",
  "oci:",
  "oci-archive:",
]

const podmanCurrentImageFacts = [
  "DOCKER_PLATFORM",
  "PODMAN_IMAGE_ID",
  "_IMAGE_ARCHITECTURE",
  "_IMAGE_CMD",
  "_IMAGE_CONFIG_DIGEST",
  "_IMAGE_ENTRYPOINT",
  "_IMAGE_ONBUILD",
  "_IMAGE_OS",
  "_IMAGE_USER",
  "_IMAGE_VARIANT",
]

proc projectPodmanMarkHistory*(extracted, current: ChalkDict): ChalkDict =
  ## Keep only schema-declared chalk-time history from an embedded mark.
  ## Local inspection owns current image facts, even when inspection could not
  ## supply a value. This prevents a mark from filling gaps with stale or
  ## attacker-controlled runtime metadata.
  result = ChalkDict()
  if extracted == nil:
    return
  for key, value in extracted:
    if key in podmanCurrentImageFacts or (current != nil and key in current):
      continue
    let section = "keyspec." & key
    if not sectionExists(section):
      continue
    let
      kind = attrGetOpt[int](section & ".kind")
      expectedType = attrGetOpt[Con4mType](section & ".type")
    if kind.isNone() or kind.get() notin [
      int(KtChalkableHost),
      int(KtChalk),
    ]:
      continue
    if expectedType.isNone() or not value.checkAutoType(expectedType.get()):
      continue
    result[key] = value

proc registryPushReference*(name: string): string =
  if name.startsWith("docker://"):
    return name["docker://".len .. ^1]
  if "://" in name:
    return ""
  for prefix in nonRegistryPushTransports:
    if name.startsWith(prefix):
      return ""
  return name

proc collectPublishedRepo*(name: string, chalk: ChalkObj) =
  ## Capture the exact registry reference from a successful push. The same
  ## fetched manifest supplies both report identities and signing identities.
  let registryName = registryPushReference(name)
  if registryName == "":
    return
  let parsedRef = parseImage(
    registryName,
    defaultTag = (if "@" in registryName: "" else: "latest"),
  ).normalize()
  if parsedRef.repo == "":
    return
  try:
    let top = fetchManifest(parsedRef, fetchConfig = false)
    var fetched: DockerManifest
    for candidate in top.allImages().all():
      let image = fetchImageManifest(candidate.asImage(), DockerPlatform(nil),
                                     ifManySystemPlatform = false,
                                     fetchConfig = false)
      if image.config == nil or
          image.config.digest.extractDockerHash() != chalk.imageId.extractDockerHash():
        continue
      if fetched != nil and fetched.digest != image.digest:
        trace("podman: published image identity is ambiguous")
        return
      fetched = image
    if fetched == nil:
      trace("podman: published manifest does not match the local image")
      return
    let
      listDigest =
        if top.kind == DockerManifestType.list: top.digest
        elif fetched.list != nil: fetched.list.digest
        else:                   ""
      publication = podman_types.PodmanPublication(
        reference:   parsedRef,
        imageDigest: fetched.digest,
        listDigest:  listDigest,
      )
      imageRepo = fetched.asImageRepo(
        tags = (if parsedRef.tag != "": @[parsedRef.tag] else: @[]),
      )
    if listDigest != "":
      imageRepo.listDigests.incl(listDigest.extractDockerHash())

    if chalk.cache == nil:
      chalk.cache = RootRef(podman_types.PodmanArtifactCache())
    podman_types.PodmanArtifactCache(chalk.cache).publications.add(publication)
    chalk.repos[parsedRef.repo] =
      imageRepo + chalk.repos.getOrDefault(parsedRef.repo)
  except:
    trace("podman: could not fetch the published image manifest")

proc imageId*(exe, image: string,
              cancellation: var Option[podman_types.ChildResult]): string =
  ## Config digest of a local image, or "" if it cannot be determined.
  let r = runCaptured(exe, @["image", "inspect", image, "--format", "json"])
  if isCancellation(r.child):
    cancellation = some(r.child)
    return ""
  if r.child.kind != podman_types.ceExited or r.child.exitCode != 0:
    return ""
  try:
    let parsed = parseJson(r.stdout)
    if parsed.kind != JArray or len(parsed) == 0:
      return ""
    return parsed[0]{"Id"}.getStr()
  except:
    return ""

proc extractImageMark*(exe, image: string,
                       cancellation: var Option[podman_types.ChildResult]):
                      Option[string] =
  ## Text of /chalk.json inside an image, without running it.
  ##
  ## `podman create` makes a container but never starts it, so this works on
  ## images whose entrypoint could not run here -- including ones with no shell
  ## at all. none() means the image carries no mark, which is not an error.
  let created = runCaptured(exe, @["create", image, podmanCreatePlaceholderCommand])
  if isCancellation(created.child):
    cancellation = some(created.child)
    return none(string)
  if created.child.kind != podman_types.ceExited or created.child.exitCode != 0:
    trace("podman: could not create container from " & image &
          " to read its mark: " & created.stderr.strip())
    return none(string)
  let containerId = created.stdout.strip()
  if containerId == "":
    return none(string)

  try:
    let (markStream, markTmp) = getNewTempFile(suffix = "chalk.json")
    markStream.close()  # release the fd so podman can write to it
    let copied = runCaptured(exe, @["cp", containerId & ":/chalk.json", markTmp])
    if isCancellation(copied.child):
      cancellation = some(copied.child)
      return none(string)
    if copied.child.kind != podman_types.ceExited or copied.child.exitCode != 0:
      # An unmarked image is the common case here, not a failure.
      trace("podman: " & image & ": no /chalk.json (" &
            copied.stderr.strip() & ")")
      return none(string)
    let mark = tryToLoadFile(markTmp)
    if mark == "":
      return none(string)
    return some(mark)
  finally:
    let removed = runCaptured(exe, @["rm", "--force", containerId])
    if removed.child.kind != podman_types.ceExited or removed.child.exitCode != 0:
      trace("podman: could not remove scratch container " & containerId)

proc collectRepos*(exe, image: string, chalk: ChalkObj,
                   cancellation: var Option[podman_types.ChildResult]) =
  ## Populate chalk.repos for a pulled image from its local registry tags.
  ##
  ## Signature verification requires registry manifests in chalk.repos.
  ## Podman's RepoTags identify which registry references to fetch.
  ##
  ## Digests come from the REGISTRY, not from podman's local RepoDigests, for
  ## the same reason docker/collect.nim fetches manifests: the two disagree.
  ## Verified against a local registry -- podman recorded
  ## sha256:3735273c... for an image the registry serves as sha256:c4e96fce...,
  ## and signing the locally recorded digest fails with "not found" because no
  ## such manifest exists there. Only the registry can say what was actually
  ## stored.
  ##
  let r = runCaptured(exe, @["image", "inspect", image, "--format", "json"])
  if isCancellation(r.child):
    cancellation = some(r.child)
    return
  if r.child.kind != podman_types.ceExited or r.child.exitCode != 0:
    return

  var refs: seq[string]
  try:
    let parsed = parseJson(r.stdout)
    if parsed.kind != JArray or len(parsed) == 0:
      return
    for item in parsed[0]{"RepoTags"}.getElems():
      let name = item.getStr()
      if name != "" and name notin refs:
        refs.add(name)
  except:
    trace("podman: could not read registry references for " & image & ": " &
          getCurrentExceptionMsg())
    return

  for name in refs:
    let parsedRef = parseImage(name, defaultTag = "")
    if parsedRef.repo == "" or parsedRef.tag == "":
      continue
    try:
      let
        # A standalone manifest needs its config blob to check the platform.
        fetched   = fetchImageManifest(parsedRef, chalk.platform,
                                       ifManySystemPlatform = false,
                                       fetchConfig          = chalk.platform.isKnown())
        imageRepo = fetched.asImageRepo(tags = @[parsedRef.tag])
      chalk.repos[parsedRef.repo] =
        imageRepo + chalk.repos.getOrDefault(parsedRef.repo)
      trace("podman: collected registry manifest for " & name & " @ " & fetched.digest)
    except:
      # Not published yet, unreachable registry, or auth we do not have. Not
      # an error: there is simply nothing there to attest against.
      trace("podman: could not fetch manifest for " & name & ": " &
            getCurrentExceptionMsg())

  if len(chalk.repos) == 0:
    trace("podman: " & image &
          " has no reachable registry manifests; nothing to attest")

proc collectLocalImageMetadata*(exe: string, chalk: ChalkObj,
                               cancellation: var Option[podman_types.ChildResult]) =
  let r = runCaptured(exe, @["image", "inspect", chalk.imageId, "--format", "json"])
  if isCancellation(r.child):
    cancellation = some(r.child)
    return
  if r.child.kind != podman_types.ceExited or r.child.exitCode != 0:
    return
  let inspected = parseInspectedBaseImage(r.stdout)
  if inspected.isNone() or inspected.get().imageId.extractDockerHash() != chalk.imageId.extractDockerHash():
    return
  let img = parseJson(r.stdout)[0]
  if chalk.cache == nil:
    chalk.cache = RootRef(podman_types.PodmanArtifactCache())
  podman_types.PodmanArtifactCache(chalk.cache).imageMetadata = img
  let os = img{"Os"}.getStr()
  let arch = img{"Architecture"}.getStr()
  if os != "" and arch != "":
    chalk.platform = DockerPlatform(os: os, architecture: arch, variant: img{"Variant"}.getStr())
  chalk.collectedData.merge(inspectedImageFields(img, chalk.imageId))

proc scanPodmanImage*(exe, image: string,
                      cancellation: var Option[podman_types.ChildResult]):
                     Option[ChalkObj] =
  ## Build a ChalkObj for a local image, carrying its mark when it has one.
  ##
  ## No chalkId is supplied: the podman codec derives it from the extracted
  ## mark, so scanning must not mint a new identity for an existing artifact.
  let id = imageId(exe, image, cancellation)
  if cancellation.isSome():
    return none(ChalkObj)
  if id == "":
    return none(ChalkObj)

  let chalk = newChalk(
    name         = image,
    resourceType = {ResourceImage},
    codec        = getPluginByName("podman"),
    imageId      = id,
    cache        = RootRef(podman_types.PodmanArtifactCache()),
  )
  chalk.cachedEndingHash = id
  collectLocalImageMetadata(exe, chalk, cancellation)
  if cancellation.isSome():
    return none(ChalkObj)

  # Use the same immutable config digest for metadata and mark extraction. A
  # mutable tag may be retargeted between the two reads.
  let mark = extractImageMark(exe, id, cancellation)
  if cancellation.isSome():
    return none(ChalkObj)
  if mark.isSome():
    try:
      if not recognizablePodmanMark(parseJson(mark.get())):
        raise newException(ValueError, "unrecognized mark")
      let extracted = extractOneChalkJson(mark.get(), image)
      if "CHALK_ID" in extracted:
        let identity = extracted["CHALK_ID"]
        if identity.isNil() or identity.kind != MkStr:
          warn("podman: invalid image mark identity")
          return none(ChalkObj)
      chalk.collectedData.merge(
        projectPodmanMarkHistory(extracted, chalk.collectedData),
      )
      chalk.extract    = extracted
      chalk.cachedMark = mark.get()
      chalk.marked     = true
    except:
      warn("podman: could not parse chalk mark from " & image & ": " &
           getCurrentExceptionMsg())
      addUnmarked(image)
  else:
    addUnmarked(image)

  return some(chalk)
