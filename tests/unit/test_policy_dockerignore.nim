import std/os
import ../../src/policy/api
import ../../src/policy/dockerignore

template assertEq(a, b: untyped) =
  doAssert a == b, $a & " != " & $b

proc testParse() =
  let ignore = parseDockerignore("""
# comment

/vendor
node_modules/
!vendor/keep
*.log
[unclosed
""")
  assertEq(ignore.patterns, @["vendor", "node_modules/", "!vendor/keep", "*.log"])
  assertEq(ignore.invalid, @["[unclosed"])
  doAssert ignore.isIgnored("vendor/x/package-lock.json")
  doAssert not ignore.isIgnored("vendor/keep")
  doAssert ignore.isIgnored("node_modules/a/package.json")
  doAssert ignore.isIgnored("debug.log")
  # `*` does not cross `/`, as in docker
  doAssert not ignore.isIgnored("sub/debug.log")
  doAssert not ignore.isIgnored("")
  doAssert not ignore.isIgnored("src/package.json")
  doAssert ignore.prunes("node_modules")
  # a negation may re-include something below it
  doAssert not ignore.prunes("vendor")
  doAssert not DockerIgnore().isIgnored("anything")

proc testClean() =
  # as moby's filepath.Clean of each pattern
  let ignore = parseDockerignore("./secrets\na//b/\nc/../d\n!./e/./f\n/../g\n../h\n")
  assertEq(ignore.patterns, @["secrets", "a/b/", "d", "!e/f", "g", "../h"])
  doAssert ignore.isIgnored("secrets/.env")
  doAssert ignore.isIgnored("a/b/c")
  doAssert ignore.isIgnored("d")
  doAssert not ignore.isIgnored("c/d")
  # a cleaned negation re-includes what docker sends
  doAssert not parseDockerignore("cert.pem\n!./cert.pem\n").isIgnored("cert.pem")
  # as moby's ignorefile.ReadAll: BOM dropped, only a leading `#` comments
  assertEq(parseDockerignore("\xEF\xBB\xBF.env\n  #x\n#y\n").patterns, @[".env", "#x"])

proc testLoad() =
  let dir = getTempDir() / "chalk_test_policy_dockerignore"
  removeDir(dir)
  createDir(dir / "ctx")
  defer: removeDir(dir)
  let ctx = dir / "ctx"
  let dockerfile = dir / "Dockerfile.app"
  assertEq(ctx.dockerignorePath(), "")
  assertEq(loadDockerignore(ctx).patterns.len, 0)
  writeFile(ctx / ".dockerignore", "vendor\n")
  assertEq(loadDockerignore(ctx, dockerfile).patterns, @["vendor"])
  # the Dockerfile's own ignore file takes precedence
  writeFile(dockerfile & ".dockerignore", "build\n")
  assertEq(ctx.dockerignorePath(dockerfile), dockerfile & ".dockerignore")
  let ignore = loadDockerignore(ctx, dockerfile)
  assertEq(ignore.patterns, @["build"])
  assertEq(ignore.path, dockerfile & ".dockerignore")
  assertEq(loadDockerignore(ctx).patterns, @["vendor"])

  # only the main context uses the Dockerfile's ignore file
  let input = PolicyInput(command: "build", contextDirs: @[ctx, dir],
                          mainContextDir: ctx, dockerfilePath: dockerfile)
  assertEq(input.mainContextDockerfile(ctx), dockerfile)
  assertEq(input.mainContextDockerfile(dir), "")
  # a stdin or remote main context leaves only named contexts
  let named = PolicyInput(command: "build", contextDirs: @[dir], dockerfilePath: dockerfile)
  assertEq(named.mainContextDockerfile(dir), "")

proc testContainerignorePrecedence() =
  let dir = getTempDir() / "chalk_test_policy_containerignore"
  removeDir(dir)
  createDir(dir / "ctx")
  defer: removeDir(dir)
  let ctx = dir / "ctx"
  let cf = ctx / "Containerfile.app"

  # 4. Fallback to <dir>/.dockerignore when nothing else exists
  writeFile(ctx / ".dockerignore", "from_root_dockerignore\n")
  assertEq(ctx.dockerignorePath(cf, preferContainerignore = true), ctx / ".dockerignore")
  assertEq(ctx.dockerignorePath(cf, preferContainerignore = false), ctx / ".dockerignore")

  # 3. <dir>/.containerignore overrides <dir>/.dockerignore only for Podman
  writeFile(ctx / ".containerignore", "from_root_containerignore\n")
  assertEq(ctx.dockerignorePath(cf, preferContainerignore = true), ctx / ".containerignore")
  assertEq(loadDockerignore(ctx, cf, preferContainerignore = true).patterns,
           @["from_root_containerignore"])
  assertEq(ctx.dockerignorePath(cf, preferContainerignore = false), ctx / ".dockerignore")

  # 2. <Containerfile>.containerignore overrides <dir>/.containerignore for Podman, ignored by Docker
  writeFile(cf & ".containerignore", "from_cf_containerignore\n")
  assertEq(ctx.dockerignorePath(cf, preferContainerignore = true), cf & ".containerignore")
  assertEq(loadDockerignore(ctx, cf, preferContainerignore = true).patterns,
           @["from_cf_containerignore"])
  assertEq(ctx.dockerignorePath(cf, preferContainerignore = false), ctx / ".dockerignore")

  # 1. <Containerfile>.dockerignore wins over <Containerfile>.containerignore (Buildah 1.45.2 order)
  writeFile(cf & ".dockerignore", "from_cf_dockerignore\n")
  assertEq(ctx.dockerignorePath(cf, preferContainerignore = true), cf & ".dockerignore")
  assertEq(loadDockerignore(ctx, cf, preferContainerignore = true).patterns,
           @["from_cf_dockerignore"])
  assertEq(ctx.dockerignorePath(cf, preferContainerignore = false), cf & ".dockerignore")

testParse()
testClean()
testLoad()
testContainerignorePrecedence()
