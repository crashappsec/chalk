##
## Copyright (c) 2026, Crash Override, Inc.
##
## This file is part of Chalk
## (see https://crashoverride.com/docs/chalk)
##

## SBOMs for policy rules that check what a build depends on (packages,
## licenses). Reads the output of the `sbom` tools (`tool.syft`, CycloneDX
## JSON by default) collected by chalk (`SBOM` host key, `run_sbom_tools`),
## recorded in the chalk mark of a pushed image, or produced on demand for
## the build context (see policy/tools.nim). SPDX and syft JSON, which syft
## writes with other `syft_argv`, are read too.
## * https://cyclonedx.org/docs/1.6/json/
## * https://spdx.github.io/spdx-spec/v2.3/
## * https://github.com/anchore/syft/tree/main/schema/json

import std/[
  json,
  os,
  strutils,
]
import "."/[
  api,
  dockerignore,
  purl,
  tools,
]

export dockerignore, purl

type
  SbomPackage* = object
    name*:     string
    version*:  string
    purl*:     string
    purlType*: string # e.g. npm, pypi, golang, maven, deb
    pkgType*:  string # syft package type when recorded, e.g. npm, python, go-module
    language*: string # e.g. javascript, python, go
    ## where the package was found: relative to the build context on build,
    ## to the directory chalk scanned when it built the image on push
    location*: string # first occurrence, or the first in the evaluated context
    locations*: seq[string] # every recorded occurrence
    licenses*: seq[string] # SPDX ids, names or expressions as listed; each applies (AND)

  Sbom* = object
    source*:    string # what the SBOM describes, e.g. the scanned directory or image
    packages*:  seq[SbomPackage]
    truncated*: bool   # package count or component depth omitted content

  PolicySboms* = object
    sboms*:  seq[Sbom]
    errors*: seq[PolicyFinding]

const
  maxSbomPackages*  = 100_000
  maxComponentDepth = 8

# purl types (https://github.com/package-url/purl-spec/blob/main/PURL-TYPES.rst)
# whose language is unambiguous, for SBOMs without syft's language property
const purlLanguages = [
  ("npm",      "javascript"),
  ("pypi",     "python"),
  ("golang",   "go"),
  ("maven",    "java"),
  ("cargo",    "rust"),
  ("gem",      "ruby"),
  ("composer", "php"),
  ("nuget",    "dotnet"),
  ("pub",      "dart"),
  ("hackage",  "haskell"),
  ("cran",     "r"),
  ("swift",    "swift"),
  ("conan",    "cpp"),
]

proc languageOf(purlType: string): string =
  for (t, lang) in purlLanguages:
    if t == purlType:
      return lang
  return ""

proc add(sbom: var Sbom, pkg: SbomPackage): bool =
  ## false once the SBOM is full
  if len(sbom.packages) >= maxSbomPackages:
    sbom.truncated = true
    return false
  var pkg = pkg
  pkg.purlType = pkg.purl.purlType()
  if pkg.language == "":
    pkg.language = languageOf(pkg.purlType)
  if pkg.locations.len == 0 and pkg.location != "":
    pkg.locations.add(pkg.location)
  if pkg.locations.len > 0:
    pkg.location = pkg.locations[0]
  pkg.language = pkg.language.toLowerAscii()
  sbom.packages.add(pkg)
  return true

proc packageArray(sbom: var Sbom, node: JsonNode, field: string): seq[JsonNode] =
  # An omitted optional array denotes an empty SBOM; a present malformed
  # array or entry must reach the policy's on_error handling. Entries past
  # what the SBOM can hold are neither validated nor copied.
  if node == nil:
    return @[]
  if node.kind != JArray:
    raise newException(ValueError, field & " must be an array")
  for item in node.items():
    if len(result) >= maxSbomPackages - len(sbom.packages):
      sbom.truncated = true
      break
    if item.kind != JObject:
      raise newException(ValueError, field & " entries must be objects")
    if item{"name"} == nil or item{"name"}.kind != JString or item{"name"}.getStr() == "":
      raise newException(ValueError, field & " entries must have a package name")
    for key in ["purl", "version", "versionInfo", "type"]:
      if item.hasKey(key) and item[key].kind != JString:
        raise newException(ValueError, field & " entry " & key & " must be a string")
    result.add(item)

# CycloneDX

proc cyclonedxLocations(component: JsonNode): seq[string] =
  for p in component{"properties"}.getElems():
    let name = p{"name"}.getStr()
    if name.startsWith("syft:location:") and name.endsWith(":path"):
      let path = p{"value"}.getStr()
      if path != "" and path notin result:
        result.add(path)

proc property(component: JsonNode, name: string): string =
  for p in component{"properties"}.getElems():
    if p{"name"}.getStr() == name:
      return p{"value"}.getStr()
  return ""

proc cyclonedxLicenses(component: JsonNode): seq[string] =
  # https://cyclonedx.org/docs/1.6/json/#components_items_licenses
  # each entry is either {"license": {"id"|"name"}} or {"expression"}
  for entry in component{"licenses"}.getElems():
    let expression = entry{"expression"}.getStr()
    if expression != "":
      result.add(expression)
      continue
    let license = entry{"license"}
    let id = license{"id"}.getStr()
    if id != "":
      result.add(id)
    elif license{"name"}.getStr() != "":
      result.add(license{"name"}.getStr())

proc addComponents(sbom: var Sbom, components: JsonNode, depth: int) =
  if depth > maxComponentDepth:
    if components != nil and components.kind == JArray and len(components) > 0:
      sbom.truncated = true
    return
  let entries = sbom.packageArray(components, "components")
  for component in entries:
    let purl = component{"purl"}.getStr()
    # files and the scanned source itself are components too
    if purl != "" or component{"type"}.getStr() notin ["file", ""]:
      let added = sbom.add(SbomPackage(
        name:     component{"name"}.getStr(),
        version:  component{"version"}.getStr(),
        purl:     purl,
        pkgType:  component.property("syft:package:type"),
        language: component.property("syft:package:language"),
        locations: component.cyclonedxLocations(),
        licenses: component.cyclonedxLicenses(),
      ))
      if not added:
        return
    sbom.addComponents(component{"components"}, depth + 1)

proc parseCycloneDx(doc: JsonNode): Sbom =
  result.addComponents(doc{"components"}, 0)

# SPDX

proc isNoAssertion(license: string): bool =
  license == "" or license.toUpperAscii() in ["NOASSERTION", "NONE"]

proc spdxPurl(pkg: JsonNode): string =
  for reference in pkg{"externalRefs"}.getElems():
    if reference{"referenceType"}.getStr() == "purl":
      return reference{"referenceLocator"}.getStr()

proc spdxLocations(pkg: JsonNode): seq[string] =
  # syft writes "acquired package info from <cataloger>: <path>[, <path>]"
  let info = pkg{"sourceInfo"}.getStr()
  let i = info.rfind(": /")
  if i >= 0:
    return info[i + 2 .. ^1].split(", ")

proc spdxSourceIds(doc: JsonNode): seq[string] =
  # Explicit source identity, never the absence of optional version/purl.
  for id in doc{"documentDescribes"}.getElems():
    result.add(id.getStr())
  let documentId = doc{"SPDXID"}.getStr()
  for rel in doc{"relationships"}.getElems():
    if rel{"relationshipType"}.getStr() == "DESCRIBES" and
       rel{"spdxElementId"}.getStr() == documentId and documentId != "":
      result.add(rel{"relatedSpdxElement"}.getStr())
    elif rel{"relationshipType"}.getStr() == "DESCRIBED_BY" and
         rel{"relatedSpdxElement"}.getStr() == documentId and documentId != "":
      result.add(rel{"spdxElementId"}.getStr())

const sourcePurposes = ["FILE", "CONTAINER", "DIRECTORY"]

proc parseSpdx(doc: JsonNode): Sbom =
  let sourceIds = doc.spdxSourceIds()
  for item in result.packageArray(doc{"packages"}, "packages"):
    let purl = item.spdxPurl()
    # The scanned source (syft: the directory, file or image, with the image
    # digest as version) is not a dependency; a described application or
    # library is, even without optional version and purl metadata.
    let id = item{"SPDXID"}.getStr()
    if id != "" and id in sourceIds and
       (item{"primaryPackagePurpose"}.getStr() in sourcePurposes or
        id.startsWith("SPDXRef-DocumentRoot-")):
      continue
    var pkg = SbomPackage(
      name:     item{"name"}.getStr(),
      version:  item{"versionInfo"}.getStr(),
      purl:     purl,
      locations: item.spdxLocations(),
    )
    # https://spdx.github.io/spdx-spec/v2.3/package-information/#713-concluded-license-field
    let concluded = item{"licenseConcluded"}.getStr()
    let license =
      if not concluded.isNoAssertion(): concluded
      else: item{"licenseDeclared"}.getStr()
    if not license.isNoAssertion():
      pkg.licenses.add(license)
    if not result.add(pkg):
      return

# syft JSON

proc parseSyftJson(doc: JsonNode): Sbom =
  for artifact in result.packageArray(doc{"artifacts"}, "artifacts"):
    var pkg = SbomPackage(
      name:     artifact{"name"}.getStr(),
      version:  artifact{"version"}.getStr(),
      purl:     artifact{"purl"}.getStr(),
      pkgType:  artifact{"type"}.getStr(),
      language: artifact{"language"}.getStr(),
    )
    let locations = artifact{"locations"}
    if locations != nil:
      if locations.kind != JArray:
        raise newException(ValueError, "artifact locations must be an array")
      for location in locations.getElems():
        if location.kind != JObject or location{"path"} == nil or location{"path"}.kind != JString:
          raise newException(ValueError, "artifact locations must have a string path")
        let path = location{"path"}.getStr()
        if path != "" and path notin pkg.locations:
          pkg.locations.add(path)
    for license in artifact{"licenses"}.getElems():
      # older syft schemas list licenses as plain strings
      let value =
        if license.kind == JString: license.getStr()
        elif license{"spdxExpression"}.getStr() != "": license{"spdxExpression"}.getStr()
        else: license{"value"}.getStr()
      if value.strip() != "":
        pkg.licenses.add(value)
    if not result.add(pkg):
      return

proc describedSource(doc: JsonNode): string =
  ## what an SBOM says it describes, e.g. the directory syft scanned
  if doc{"bomFormat"}.getStr() == "CycloneDX":
    return doc{"metadata"}{"component"}{"name"}.getStr()
  if doc.hasKey("spdxVersion"):
    # syft names the document after what it scanned
    return doc{"name"}.getStr()
  let source = doc{"source"}
  return source{"metadata"}{"path"}.getStr(source{"target"}.getStr())

proc parseSbom*(doc: JsonNode, source = ""): Sbom =
  ## Packages of a CycloneDX, SPDX or syft JSON document. `source` overrides
  ## what the document says it describes. Raises `ValueError` for anything
  ## else.
  if doc == nil or doc.kind != JObject:
    raise newException(ValueError, "SBOM is not a JSON object")
  if doc{"bomFormat"}.getStr() == "CycloneDX":
    result = doc.parseCycloneDx()
  elif doc.hasKey("spdxVersion"):
    result = doc.parseSpdx()
  elif doc.hasKey("artifacts"):
    result = doc.parseSyftJson()
  else:
    raise newException(ValueError, "unsupported SBOM format, expected CycloneDX, SPDX or syft JSON")
  result.source = if source != "": source else: doc.describedSource()

proc forContext*(sbom: Sbom, root, dir: string, ignore = DockerIgnore()): Sbom =
  ## Packages of an SBOM of `root` found within `dir` and not left out of
  ## the build context by `ignore` (see `loadDockerignore`), with locations
  ## made relative to `dir`. Packages without a location are kept, as they
  ## could be anywhere.
  result = Sbom(source: dir, truncated: sbom.truncated)
  for pkg in sbom.packages:
    var p = pkg
    p.locations = @[]
    let locations = if pkg.locations.len > 0: pkg.locations else: @[pkg.location]
    for occurrence in locations:
      let location = occurrence.contextPath(root, dir)
      if location.isSome() and location.get() notin p.locations and
         not ignore.isIgnored(location.get()):
        p.locations.add(location.get())
    if p.locations.len == 0:
      continue
    p.location = p.locations[0]
    result.packages.add(p)

proc addOutput(result: var PolicySboms, rule: string, output: ToolOutput,
               root, dir: string, ignore = DockerIgnore()) =
  try:
    var sbom = output.value.parseSbom(output.image)
    if dir != "":
      sbom = sbom.forContext(root, dir, ignore)
    else:
      for p in sbom.packages.mitems():
        p.location = p.location.strip(trailing = false, chars = {'/'})
        for location in p.locations.mitems():
          location = location.strip(trailing = false, chars = {'/'})
    if sbom.truncated:
      result.errors.add(newSubjectFinding(rule, "error", sbom.source,
        "the SBOM exceeds the package count or component nesting limit; some packages were not checked"))
    result.sboms.add(sbom)
  except CatchableError:
    let where = if output.image != "": " in the chalk mark of " & output.image
                else: " of " & dir
    result.errors.add(newSubjectFinding(rule, "error", output.tool,
                                        "could not read the SBOM" & where & ": " &
                                        getCurrentExceptionMsg()))

proc hostSboms(input: PolicyInput, rule: string): ToolOutputs =
  ## chalk's SBOM, which covers the context directories below what it scanned
  try:
    result.outputs = input.host.toolOutputs("SBOM")
  except CatchableError:
    result.errors.add(newSubjectFinding(rule, "error", "SBOM",
                                        "could not read the SBOM chalk collected: " &
                                        getCurrentExceptionMsg()))
  for output in result.outputs.mitems():
    # without EXTERNAL_TOOL_DURATION, what the SBOM says it describes
    if output.root == "" and output.value.kind == JObject:
      let source = output.value.describedSource()
      if source.isAbsolute():
        output.root = source

proc policySboms*(input: PolicyInput, rule: string): PolicySboms =
  ## SBOMs of what the command builds or pushes. Errors are reported by
  ## `rule`, which must be registered with `requiresContext = true`, as
  ## build contexts are only collected for such rules.
  ##
  ## * build: per local build context directory, the SBOM chalk collected
  ##   when it covers the directory, else one produced on demand (cached for
  ##   the process). Only packages within the directory that its
  ##   `.dockerignore` does not leave out are kept, with locations relative
  ##   to it.
  ## * push: the SBOMs recorded in the pushed images' chalk marks, unfiltered:
  ##   all of the repository chalk scanned when it built the image, as the
  ##   build context is gone. Images whose mark has no SBOM (the default
  ##   marks do not record it), that are not chalked, or whose SBOM is in an
  ##   object store (`@SBOM`) are skipped and the policy passes for them.
  if input.command == "push":
    let pushed = input.pushedToolOutputs(rule, "SBOM")
    result.errors = pushed.errors
    for output in pushed.outputs:
      result.addOutput(rule, output, "", "")
    return
  let request = ToolRequest(rule: rule, kind: "sbom", key: "SBOM", what: "an SBOM",
                            runTools: true, firstOnly: true)
  let host    = input.hostSboms(rule)
  let outputs = input.contextToolOutputs(request, host.outputs)
  result.errors = host.errors & outputs.errors
  for context in outputs.contexts:
    var ignore: DockerIgnore
    try:
      ignore = loadDockerignore(context.dir, input.mainContextDockerfile(context.dir),
                                input.preferContainerignore)
    except CatchableError:
      # without it every package of the context is checked
      result.errors.add(newSubjectFinding(rule, "error", context.dir,
                                          "could not read .dockerignore: " &
                                          getCurrentExceptionMsg()))
    for output in context.outputs:
      result.addOutput(rule, output, output.root, context.dir, ignore)
