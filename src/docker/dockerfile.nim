##
## Copyright (c) 2023-2024, Crash Override, Inc.
##
## This file is part of Chalk
## (see https://crashoverride.com/docs/chalk)
##

## Dockerfile parsing

import std/[
  algorithm,
  options,
  parsecsv,
  sequtils,
  streams,
  strutils,
  tables,
  unicode,
]
import ".."/[
  types,
  utils/envvars,
  utils/json,
  utils/sets,
]
import "."/[
  ids,
]

# RUN and COPY accept << and <<-
# This one is particularly a HFS:
# RUN <<FILE1 cat > file1 && <<FILE2 cat > file2
# I am
# first
# FILE1
# I am
# second
# FILE2

# FROM [--platform=<platform>] <image> [AS <name>]
# FROM [--platform=<platform>] <image>[:<tag>] [AS <name>]
# FROM [--platform=<platform>] <image>[@<digest>] [AS <name>]
# RUN [--mount=<options>] <command>
# RUN '[' "executable", "param1", "param2" ']'
# RUN [--network] <command>
# CMD '[' ... ']
# CMD <command>
# LABEL <key>=<value> [<key>=<value>]*    # Value can be in " quotes "
# LABEL description="This text illustrates \
# that label-values can span multiple lines."
# MAINTAINER string
# EXPOSE <port>[/(tcp|udp)] ...
# ENV key=<value> [...
# ADD [--chown=<user>:<group>] [--chmod=<perms>] [--checksum=<checksum>] <src>... <dest>
#ADD [--chown=<user>:<group>] [--chmod=<perms>] ["<src>",... "<dest>"]]
#ADD --checksum=sha256:24454f830cdb571e2c4ad15481119c43b3cafd48dd869a9b2945d1036d1dc68d https://mirrors.edge.kernel.org/pub/linux/kernel/Historic/linux-0.01.tar.gz /

# ADD --link <src>... <dest>
# COPY [--chown=<user>:<group>] [--chmod=<perms>] <src>... <dest>
# COPY [--chown=<user>:<group>] [--chmod=<perms>] ["<src>",... "<dest>"]
# COPY --link <src>... <dest>
# ENTRYPOINT ["executable", "param1", "param2"]
# ENTRYPOINT command param1 param2
# VOLUME '[' "/data", ... ']' | VOLUME "/data" "/data2"
# USER <user>[:<group>]
# USER <UID>[:<GID>]
# WORKDIR /path/to/workdir
# ARG <name>[=<default value>]
# ONBUILD <INSTRUCTION> [NOT FROM OR MAINTAINER]
# STOPSIGNAL signal
# HEALTHCHECK [OPTIONS] CMD command
# HEALTHCHECK NONE
# SHELL ["executable", "parameters"]

proc fromJson*[T](json: JsonNode): T =
  if json == nil or json == newJNull():
    nil
  else:
    T(json: json)

proc evalOneVarSub(ctx:    DockerParse,
                   sub:    VarSub,
                   errors: var seq[string]): string

proc evalSubstitutions(ctx:    DockerParse,
                       t:      LineToken,
                       errors: var seq[string]): string =
  for i, s in t.contents:
    result &= s
    if i != len(t.varSubs):
      result &= ctx.evalOneVarSub(t.varSubs[i], errors)

proc evalSubstitutions(ctx:    DockerParse,
                       list:   seq[LineToken],
                       errors: var seq[string]): string =
  for item in list:
    result &= ctx.evalSubstitutions(item, errors)

proc evalFlag(ctx: DockerParse,
              flag: DfFlag,
              errors: var seq[string]): string =
  return ctx.evalSubstitutions(flag.argtoks, errors)

proc evalFlags(ctx: DockerParse,
               flags: Table[string, DfFlag],
               errors: var seq[string]): Table[string, string] =
  result = initTable[string, string]()
  for name, flag in flags:
    result[name] = ctx.evalFlag(flag, errors)

proc evalOrReturnEmptyString(ctx:    DockerParse,
                             field:  Option[LineToken] | Option[seq[LineToken]],
                             errors: var seq[string]): string =
    if not field.isSome():
        return ""
    return ctx.evalSubstitutions(field.get(), errors)

when (NimMajor, NimMinor) < (1, 7):  {.warning[LockLevel]: off.}
method repr*(x: InfoBase, ctx: DockerParse): string {.base.} =
  raise newException(Exception, "Unimplemented.")

method repr(x: FromInfo, ctx: DockerParse): string =
  var errors: seq[string] = @[]
  result = "FROM: "
  for name, flag in x.flags:
    let valid = if flag.valid: "valid" else: "NOT valid"
    result &= "(flag " & flag.name & " is " & valid & "; val = "
    result &= ctx.evalSubstitutions(flag.argtoks, errors) & ") "
  if x.image.isNone():
    result &= "image = none??; "
  else:
    result &= "image = " & ctx.evalSubstitutions(x.image.get(), errors) & "; "
  if x.asArg.isSome():
    result &= "as = " & ctx.evalSubstitutions(x.asArg.get(), errors)
  result &= "\n"

  if x.error != "":
    errors.add(x.error)

  if len(errors) != 0:
    result &= "ERRORS:\n"
    for item in errors:
      result &= item & "\n"

method repr(x: ShellInfo, ctx: DockerParse): string =
  result = "SHELL: " & $(x.json)
  if x.error != "":
    result &= " (json parse failed: " & x.error & ")"
  result &= "\n"

method repr(x: CmdInfo, ctx: DockerParse): string =
  result = "CMD: " & x.raw & "\n"
  if x.error != "":
    result &= "ERRORS:\n" & x.error & "\n"

method repr(x: EntryPointInfo, ctx: DockerParse): string =
  result = "ENTRYPOINT: " & x.raw & "\n"
  if x.error != "":
    result &= "ERRORS:\n" & x.error & "\n"

method repr(x: OnBuildInfo, ctx: DockerParse): string =
  result = "ONBUILD: " & x.raw & "\n"

method repr(x: AddInfo, ctx: DockerParse): string =
  result = "ADD " & $(x.rawSrc) & " to " & x.rawDst
  if x.error != "":
    result &= " (error: " & x.error & ")"
  result &= "\n"

method repr(x: CopyInfo, ctx: DockerParse): string =
  result = "COPY " & $(x.rawSrc) & " to " & x.rawDst
  if x.error != "":
    result &= " (error: " & x.error & ")"
  result &= "\n"

proc lexOneLineTok(ctx: DockerParse, d: DockerStatement, s: seq[Rune], i: var int): LineToken

proc lexVarSub(ctx: DockerParse, d: DockerStatement, s: seq[Rune], i: var int): VarSub =
  result = VarSub(startix: i)

  i += 1
  if s[i] == Rune('{'):
    result.brace = true
    i += 1
  else:
    result.brace = false

  let nameStart = i

  while i < s.len() and s[i].isIdContinue():
    i += 1

  result.name = $(s[nameStart ..< i])

  if result.brace == false:
    result.endix = i
    return
  case s[i]
  of Rune('}'):
    i += 1
    result.endix = i
    return
  of Rune(':'):
    i += 1
    case s[i]
    of Rune('+'):
      result.plus = true
      # Drops down below
    of Rune('-'):
      result.minus = true
      # Drops down below
    else:
      result.error = "Unterminated ${"
      result.endix = i
      return
  else:
    result.error = "Unterminated ${"
    result.endix = i
    return

  i += 1
  result.default = some(ctx.lexOneLineTok(d, s, i))
  if s[i] != Rune('}'):
    result.error = "Unterminated ${"
  else:
    i += 1

proc lexQuoted(ctx: DockerParse, d: DockerStatement, s: seq[Rune], q: Rune, i: var int):
              LineToken =
  result = LineToken(kind:      ltQuoted,
                     quoteType: some(q),
                     startix:   i,
                     line:      d.startLine)
  var val = ""
  while i < s.len():
    if s[i] == ctx.currentEscape:
      result.usedEscape = true
      i += 1
      case s[i]
      of Rune('n'):
        val &= "\n"
      of Rune('t'):
        val &= "\t"
      else:
        val &= $(s[i])
      i += 1
      continue
    if s[i] == q:
      i += 1
      result.contents.add(val)
      result.endix = i
      return
    if s[i] == Rune('$'):
      result.contents.add(val)
      val = ""
      result.varSubs.add(ctx.lexVarSub(d, s, i))
      continue
    val &= $(s[i])
    i += 1

  result.endix = i
  result.error = "Unterminated string"
  result.contents.add(val)

const nonWordRunes = [Rune('$'), Rune('"'), Rune('\''), Rune('#'), Rune('='),
                      Rune('{'), Rune('}'), Rune(':'), Rune('@')]

proc lexWord(ctx: DockerParse, d: DockerStatement, s: seq[Rune], i: var int): LineToken =
  result = LineToken(kind:      ltWord,
                     startix:   i,
                     line:      d.startLine)
  var val = ""

  while i < s.len():
    if s[i] == ctx.currentEscape:
      i += 1
      val &= $(s[i])
      i += 1
      continue
    if s[i] == Rune('$'):
      let varsub = ctx.lexVarSub(d, s, i)
      result.contents.add(val)
      val = ""
      result.varSubs.add(varsub)
      if not varsub.brace:
        result.endix = i
        return
      continue
    elif not s[i].isWhiteSpace() and s[i] notin nonWordRunes:
      val &= $(s[i])
      i = i + 1
      continue
    else:
      break

  result.contents.add(val)
  result.endix = i
  return

proc lexWhiteSpace(ctx: DockerParse, d: DockerStatement, s: seq[Rune], i: var int): LineToken =
  result = LineToken(kind:      ltSpace,
                     startix:   i,
                     line:      d.startLine)

  while i < s.len() and s[i].isWhiteSpace():  i += 1
  result.endix    = i
  result.contents = @[$(s[result.startix ..< result.endix])]

proc lexOneLineTok(ctx: DockerParse, d: DockerStatement, s: seq[Rune], i: var int): LineToken =
  let c = s[i]
  case c
  of Rune('"'), Rune('\''):
    i += 1
    return ctx.lexQuoted(d, s, c, i)
  of Rune('$'):
    return ctx.lexWord(d, s, i)
  else:
    if c.isWhiteSpace():
      return ctx.lexWhiteSpace(d, s, i)
    if c == ctx.currentEscape or c notin nonWordRunes:
      return ctx.lexWord(d, s, i)
    let startix = i
    i += 1
    result = LineToken(kind:      ltOther,
                       startix:   startix,
                       endix:     i,
                       contents:  @[$(c)],
                       line:      d.startLine)

proc lexSubableLine(ctx: DockerParse, d: DockerStatement, s: string): seq[LineToken] =
  let all = s.toRunes()
  var i   = 0
  while i < len(all):
    result.add(ctx.lexOneLineTok(d, all, i))

proc skipWhiteSpace(toks: seq[LineToken], i: var int) {.inline.} =
  if i < len(toks) and toks[i].kind == ltSpace:
    i += 1

proc peekUntilWhiteSpace(toks: seq[LineToken], i: var int): seq[LineToken] =
  result = @[]
  for tok in toks[i..^1]:
    if tok.kind == ltSpace:
      break
    result.add(tok)

proc takeUntilWhiteSpace(toks: seq[LineToken], i: var int): seq[LineToken] =
  result = peekUntilWhiteSpace(toks, i)
  i += len(result)

proc parseOneFlag(ctx: DockerParse, toks: seq[LineToken], i: var int):
                 Option[DfFlag] =
  let candidates = peekUntilWhiteSpace(toks, i)

  # flag requires at least 3 tokens -
  # * --<flag>
  # * =
  # <value>
  if len(candidates) < 3:
    return none(DfFlag)

  # check first 2 tokens are expected type
  if candidates[0].kind != ltWord:
    return none(DfFlag)
  if candidates[1].kind != ltOther:
    return none(DfFlag)
  # flag has to start with --<flag>
  if not candidates[0].contents[0].startsWith("--"):
    return none(DfFlag)
  # next token must be =
  if candidates[1].contents != @["="]:
    return none(DfFlag)

  i += len(candidates)
  let name = candidates[0]
  # Note: if it's an invalid flag name, this truncates what was there.
  let res = DfFlag(
    name:    name.contents[0],
    # flag name cannot use subs like --$flag
    valid:   len(name.varSubs) == 0 and not name.usedEscape,
    argtoks: candidates[2..^1],
  )
  return some(res)

proc basicParseAllFlags(ctx: DockerParse, toks: seq[LineToken], i: var int):
                       Table[string, DfFlag] =
  while true:
    let oneOptFlag = ctx.parseOneFlag(toks, i)
    if oneOptFlag.isSome():
      let flag = oneOptFlag.get()
      result[flag.name] = flag
    else:
      break
    skipWhiteSpace(toks, i)

proc nestedSubstitution(ctx:    DockerParse,
                        val:    string,
                        errors: var seq[string]): string =
  if "$" notin val: return val
  let
    starterrlen = len(errors)
    toks        = ctx.lexSubableLine(DockerStatement(), val)

  result = ctx.evalSubstitutions(toks, errors)

  if len(errors) != starterrlen:
    errors.add("Error when attempting environment substitution on value " &
      "provided from an env var.  Value was: " & val)

proc evalOneVarSub(ctx:    DockerParse,
                   sub:    VarSub,
                   errors: var seq[string]): string =
  let name = sub.name.toUpperAscii()
  var
    found = false
    val   = ""
    key   = ""
  if sub.name in ctx.envs:
    key = sub.name
  elif name in ctx.envs:
    key = name
  if key != "":
    found = true
    val   = ctx.envs[key]
    if key in ctx.baseDependentEnvs:
      if ctx.baseEnvScope:
        ctx.sawBaseEnv = true
      else:
        errors.add("Variable '" & key &
                   "' depends on the base image environment.")
  elif sub.name in ctx.args:
    found = true
    val   = ctx.args[sub.name]
  elif name in ctx.args:
    found = true
    val   = ctx.args[name]

  if found:
    if sub.plus:
      if val != "":
        return ctx.evalSubstitutions(sub.default.get(), errors)
      return ""
    if sub.minus and val == "":
      return ctx.evalSubstitutions(sub.default.get(), errors)
    return ctx.nestedSubstitution(val, errors)

  # Undeclared in the Containerfile, so the base image may set it. The host
  # environment is deliberately not consulted: it would shadow --build-arg
  # values and does not reach the build. A malformed `${` stays an error.
  let fromBaseEnv = ctx.baseEnvScope and sub.error == ""
  if fromBaseEnv:
    ctx.sawBaseEnv = true
  if sub.minus:
    return ctx.evalSubstitutions(sub.default.get(), errors)
  if sub.plus or fromBaseEnv:
    return ""

  errors.add("Variable '" & name & "' was not set; using the empty string.")

  return ""

# Cannot have substitutions, so it's easy to parse.
proc parseArg(ctx: DockerParse, t: DockerCommand, heading: Table[string, string]) =
  let i = t.rawArg.find("=")
  let name = unicode.strip(if i < 0: t.rawArg else: t.rawArg[0 ..< i])
  if name in ctx.inArgs:
    ctx.args[name] = ctx.inArgs[name]
  elif i >= 0:
    ctx.args[name] = unicode.strip(t.rawArg[i + 1 .. ^1])
  elif name notin ctx.args:
    ctx.args[name] = heading.getOrDefault(name)

template inBaseEnvScope(ctx: DockerParse, body: untyped) =
  ## Evaluates `body` where variables may come from the base image; sets
  ## `ctx.sawBaseEnv` when one was used.
  ctx.baseEnvScope = true
  ctx.sawBaseEnv   = false
  try:
    body
  finally:
    ctx.baseEnvScope = false

proc evalEnvValue(ctx:    DockerParse,
                  toks:   seq[LineToken],
                  errors: var seq[string]): string =
  ctx.inBaseEnvScope:
    result = ctx.evalSubstitutions(toks, errors)

proc parseEnvNoEq(ctx: DockerParse, toks: seq[LineToken]): seq[string] =
  if toks[0].kind != ltWord or len(toks[0].varSubs) != 0:
    return @["Expected a single non-quoted word w/o $ subs on the LHS"]

  var errs: seq[string] = @[]

  let key = toks[0].contents[0]
  ctx.envs[key] = ctx.evalEnvValue(toks[2 .. ^1], errs)
  if ctx.sawBaseEnv:
    ctx.baseDependentEnvs.incl(key)
  else:
    ctx.baseDependentEnvs.excl(key)

  return errs

proc parseEnvWithEq(ctx: DockerParse, toks: seq[LineToken]): seq[string] =
  var
    toApply: Table[string, string]
    unknown: HashSet[string]
    errs:    seq[string] = @[]
    i:       int         = 0
    n:       int
    rhs:     string

  while true:
    n = i
    if toks[i].kind != ltWord or len(toks[i].varSubs) != 0:
      errs.add("Invalid word value on the RHS, must be a single item")
      return
    i = i + 1
    if toks[i].contents[0] != "=":
      errs.add("Expected '=' after " & toks[i].contents)
      return
    i = i + 1

    let start = i
    while i < len(toks) and toks[i].kind != ltSpace:
      i = i + 1
    rhs = ctx.evalEnvValue(toks[start ..< i], errs)
    if ctx.sawBaseEnv:
      unknown.incl(toks[n].contents[0])

    toApply[toks[n].contents[0]] = rhs
    toks.skipWhiteSpace(i)
    if i == len(toks): break

  for k, v in toApply:
    ctx.envs[k] = v
    if k in unknown:
      ctx.baseDependentEnvs.incl(k)
    else:
      ctx.baseDependentEnvs.excl(k)

  return errs

# Returns any errors.
proc parseEnv(ctx: DockerParse, t: DockerCommand): seq[string] =
  let toks = ctx.lexSubableLine(t, t.rawArg)

  if len(toks) == 0:
    return @["No argument to ENV given."]
  if len(toks) < 3:
    return @["No value set."]

  case toks[1].kind
  of ltSpace:
    return ctx.parseEnvNoEq(toks)
  of ltOther:
    if toks[1].contents[0] != "=":
      return
    return ctx.parseEnvWithEq(toks)
  else:
    return @["Expected the 3rd token to be a = or a space"]

proc parseAddOrCopy[T: InfoBase](ctx: DockerParse, t: DockerCommand): T =
  let toks = ctx.lexSubableLine(t, t.rawArg)
  var i    = 0
  var args: seq[string]
  var errs: seq[string]

  result       = T(startLine: t.startLine, endLine: t.endLine)
  result.flags = ctx.basicParseAllFlags(toks, i)

  skipWhiteSpace(toks, i)

  if len(toks) == i:
    result.error = "No arguments given"
    return

  # Paths may use the base image's environment (`COPY . $HOME/app`); they
  # never select an image, so an unknown value is not an error.
  ctx.inBaseEnvScope:
    while i != len(toks):
      if toks[i].kind == ltOther:
        result.error = "Unknown token in argument"
        return
      args.add(ctx.evalSubstitutions(toks[i], errs))
      i += 1
      skipWhiteSpace(toks, i)

  result.rawDst = args[^1]
  result.rawSrc = args[0 ..< ^1]

  if len(errs) != 0:
    result.error = errs.join("\n")

iterator runFlags(line: string, escape: char): string =
  ## Dockerfile builder flags are unquoted before their CSV values are parsed.
  var i = 0
  while i < line.len:
    while i < line.len and line[i] in Whitespace:
      inc i
    if not line.continuesWith("--", i):
      break
    var word = ""
    var quote = '\0'
    while i < line.len:
      let c = line[i]
      inc i
      if c == escape and i < line.len:
        word.add(line[i])
        inc i
      elif quote == '\0' and c in Whitespace:
        break
      elif c == quote:
        quote = '\0'
      elif quote == '\0' and c in {'"', '\''}:
        quote = c
      else:
        word.add(c)
    if word == "--":
      break
    yield word

proc parseRun(ctx: DockerParse, t: DockerCommand): RunInfo =
  result = RunInfo(startLine: t.startLine, endLine: t.endLine)
  const prefix = "--mount="
  for word in runFlags(t.rawArg, char(ctx.currentEscape)):
    if not word.startsWith(prefix):
      continue
    var csv: CsvParser
    csv.open(newStringStream(word[prefix.len .. ^1]), "RUN --mount")
    try:
      if not csv.readRow():
        result.error = "missing value for --mount"
      # Buildah expands the whole flag first (imagebuilder/dispatchers.go).
      # Policy considers explicit source fields and leaves base-controlled paths alone.
      for field in csv.row:
        let sub = field.rfind("${")
        if sub >= 0 and field.find('}', sub + 2) < 0:
          result.unknownMount = true
          continue
        let parts = field.split('=', maxsplit = 1)
        if strutils.strip(parts[0]).toLowerAscii() != "from":
          continue
        if parts.len == 1:
          result.unknownMount = true
          continue
        var errors: seq[string]
        ctx.inBaseEnvScope:
          let toks = ctx.lexSubableLine(t, strutils.strip(parts[1]))
          let source = ctx.evalSubstitutions(toks, errors)
          if ctx.sawBaseEnv or errors.len > 0:
            result.unknownMount = true
          elif source != "":
            result.mounts.add(source)
    except CatchableError:
      result.error = "could not parse RUN --mount: " & getCurrentExceptionMsg()
    finally:
      csv.close()

proc parseFrom(ctx: DockerParse, t: DockerCommand): FromInfo =
  let toks = ctx.lexSubableLine(t, t.rawArg)
  var i    = 0

  result       = FromInfo(startLine: t.startLine, endLine: t.endLine)
  result.flags = ctx.basicParseAllFlags(toks, i)

  skipWhiteSpace(toks, i)

  let spec = takeUntilWhiteSpace(toks, i)
  if len(spec) == 0 or spec[0].kind != ltWord:
    result.error = "No image name provided."
    return
  result.image = some(spec)

  skipWhiteSpace(toks, i)
  if i == len(toks): return

  let t = toks[i]
  if t.kind != ltWord or len(t.varSubs) != 0 or
     t.contents[0].toUpperAscii() != "AS":
    result.error = "Expected end of command or 'AS' but got extra crap"
    return

  i += 1
  skipWhiteSpace(toks, i)

  if i == len(toks):
    result.error = "Got 'AS' without an argument"
    return

  if toks[i].kind == ltOther:
    result.error = "Got puncuation instead of a name for 'AS' argument"
    return

  result.asArg = some(toks[i])
  if i + 1 < len(toks):
    result.error = "Expected end of command but got extra crap"

proc parseLabel(ctx: DockerParse, t: DockerCommand): LabelInfo =
  result   = LabelInfo(startLine: t.startLine, endLine: t.endLine)
  let toks = ctx.lexSubableLine(t, t.rawArg)
  var
    i      = 0
    errs: seq[string]

  skipWhiteSpace(toks, i)
  while i + 2 < len(toks):
    if toks[i].kind == ltOther:
      result.error = "Expected a label (got punctuation)"
      return
    let label = ctx.evalSubstitutions(toks[i], errs)
    i += 1
    if toks[i].kind != ltOther or toks[i].contents[0] != "=":
      result.error = "Expected '='"
      return
    i += 1
    case toks[i].kind
    of ltSpace:
      result.labels[label] = ""
    of ltOther:
      result.error = "Expected a label value"
      return
    else:
      result.labels[label] = ctx.evalSubstitutions(toks[i], errs)
      i += 1
    skipWhiteSpace(toks, i)

proc parseShell(ctx: DockerParse, t: DockerCommand): ShellInfo =
  result = ShellInfo(startLine: t.startLine, endLine: t.endLine)
  try:
    let json = parseJson(t.rawArg)
    if json.getElems().len() == 0:
      result.error = "JSON was not a list (or an empty list)"
    else:
      result.json = json
  except:
    dumpExOnDebug()
    result.error   = "JSON did not parse."

proc parseEntryPoint(ctx: DockerParse, t: DockerCommand): EntryPointInfo =
  let s  = unicode.strip(t.rawArg)
  result = EntryPointInfo(raw: s, startLine: t.startLine, endLine: t.endLine)

  if s.startsWith("["):
    try:
      result.json = parseJson(s)
    except:
      result.error = "Argument started with '[' but wasn't valid JSON"
  else:
    result.str = s

proc parseCmd(ctx: DockerParse, t: DockerCommand): CmdInfo =
  let s = unicode.strip(t.rawArg)
  result = CmdInfo(raw: s, startLine: t.startLine, endLine: t.endLine)

  if s.startsWith("["):
    try:
      result.json = parseJson(s)
    except:
      dumpExOnDebug()
      result.error = "Argument started with '[' but wasn't valid JSON"
  else:
    result.str = s

proc parseUserInfo(ctx: DockerParse, t: DockerCommand): UserInfo =
  return UserInfo(str: unicode.strip(t.rawArg), startLine: t.startLine, endLine: t.endLine)

proc parseOnBuild(ctx: DockerParse, t: DockerCommand): OnBuildInfo =
  return OnBuildInfo(raw: t.rawArg, startLine: t.startLine, endLine: t.endLine)

proc `$`(p: TopLevelToken): string =
  result = "[" & $(p.kind) & " @" & $(p.startLine)

  case p.kind
  of tltCommand:
    result &= ": " & p.cmd.name & " " & p.cmd.rawArg & "]"
  of tltDirective:
    result &= ": " & p.directive.name & " " & p.directive.rawArg & "]"
  else:
    result &= "]"

proc `$`(p: DockerParse): string =
  for token in p.tokens: result &= $token & "\n"

proc `$`*(i: ShellInfo): string =
  return $(i.json)

proc `$`*(i: CmdInfo | EntryPointInfo): string =
  if i.json != nil:
    return $(i.json)
  return i.str

template eqByString(t: untyped) =
  proc `==`*(a, b: t): bool =
    if isNil(a) or isNil(b):
      return isNil(a) == isNil(b)
    return $a == $b

eqByString(ShellInfo)
eqByString(CmdInfo)
eqByString(EntryPointInfo)

proc newTok(ctx: DockerParse, kind: TopLevelTokenType): TopLevelToken =
  result = TopLevelToken(kind: kind, startLine: ctx.curLine, errors: @[])
  ctx.tokens.add(result)

proc parseHashLine(ctx: DockerParse, line: string) =
  let eqLoc = line.find("=")

  if eqLoc == -1:
    discard ctx.newTok(tltComment)
    return

  let
    # Since the only valid commands right now are ascii, we can
    # skip unicode handling here.
    name = unicode.strip(line[1 ..< eqLoc]).toLowerAscii()
    arg  = unicode.strip(line[eqLoc + 1 .. ^1])
    tok  = ctx.newTok(tltDirective)

  tok.directive = DockerDirective(name:      name,
                                  rawArg:    arg,
                                  startLine: ctx.curLine,
                                  endLine:   ctx.curLine)
  if name == "escape":
    case arg.runeLen()
    of 1:
      tok.directive.escapeChar  = some(arg.runeAt(0))
      ctx.currentEscape         = arg.runeAt(0)
    of 0:
      tok.errors.add("escape directive without an escape character provided")
    else:
      tok.directive.escapeChar  = some(arg.runeAt(0))
      ctx.currentEscape         = arg.runeAt(0)
      tok.errors.add("Escape character is multi-byte... not allowed.")

  if name notin ["syntax", "escape", "check"]:
    return

  if name in ctx.directives:
    tok.errors.add("Docker directive '" & name & "' has already appeared")

  trace("docker: directive " & name & "=" & tok.directive.rawArg)
  ctx.directives[name] = tok.directive

proc topLevelCmdParse(s: string): (string, string) =
  let asRunes = s.toRunes()
  var name: string
  var rest: string
  var started  = false
  var haveName = false

  for i, item in asRunes:
    if not started:
       if item.isWhiteSpace(): continue
       name = $(item)
       started = true
       continue
    elif not haveName:
      if item.isWhiteSpace():
        haveName = true
      else:
        name &= $(item)
      continue

    # skip any additional whitespace between command name and arguments
    if rest.len == 0 and item.isWhiteSpace():
      continue

    rest &= $(item)

  return (name.toUpperAscii(), rest)

proc parseCommandLine(ctx: DockerParse) =
  var cmd: DockerCommand
  let line = ctx.sourceLines[ctx.curLine]

  if ctx.expectContinuation:
    cmd = ctx.cachedCommand
    cmd.rawArg &= line
    cmd.continuationLines.add(ctx.curLine)
    cmd.endLine = ctx.curLine
  else:
    let tok = ctx.newTok(tltCommand)
    # Not parsing the command until after we read the joined lines
    cmd = DockerCommand(rawArg: line, startLine: ctx.curLine, endLine: ctx.curLine)
    ctx.commands.add(cmd)
    tok.cmd = cmd

  let (runeLast, rlen) = cmd.rawArg.lastRune(cmd.rawArg.len() - 1)

  if runeLast == ctx.currentEscape:
    cmd.rawArg = cmd.rawArg[0 ..< cmd.rawArg.len() - rlen]
    ctx.expectContinuation = true

    ctx.cachedCommand = cmd
    return

  ctx.expectContinuation = false
  (cmd.name, cmd.rawArg) = topLevelCmdParse(cmd.rawArg)

  ctx.commands.add(cmd)

proc topLevelLex(ctx: DockerParse) =
  for i, srcline in ctx.sourceLines:
    ctx.curLine = i
    let line = unicode.strip(srcline)
    if len(line) == 0:
      ctx.expectContinuation = false
      discard ctx.newTok(tltWhiteSpace)
    elif ctx.expectContinuation or line[0] != '#':
      ctx.parseCommandLine() # Don't send me the stripped version.
    else:
      ctx.expectContinuation = false
      ctx.parseHashLine(line)

proc baseDockerParse(s: Stream): DockerParse =
  result = DockerParse(stream: s, sourceLines: s.readAll().splitLines(),
                       currentEscape: Rune('\\'))
  result.topLevelLex()

template firstFromCheck() =
  if not gotFirstFrom:
    errors.add("Got bad commands before first FROM")
    gotFirstFrom = true # Don't keep erroring

type
  ContainerInstruction* = enum
    ciAdd, ciArg, ciCmd, ciCopy, ciEntrypoint, ciEnv, ciExpose, ciFrom,
    ciHealthcheck, ciLabel, ciMaintainer, ciOnbuild, ciRun, ciShell,
    ciStopsignal, ciUser, ciVolume, ciWorkdir

  ContainerfileIssueKind* = enum
    cfikSyntax, cfikVariableDependent, cfikUnsupportedForm, cfikMissingFrom,
    cfikTargetUnavailable

  ContainerfileIssue* = object
    kind*:        ContainerfileIssueKind
    instruction*: Option[ContainerInstruction]
    line*:        Option[int]

proc containerInstruction(name: string): Option[ContainerInstruction] =
  case name
  of "ADD":        some(ciAdd)
  of "ARG":        some(ciArg)
  of "CMD":        some(ciCmd)
  of "COPY":       some(ciCopy)
  of "ENTRYPOINT": some(ciEntrypoint)
  of "ENV":        some(ciEnv)
  of "EXPOSE":     some(ciExpose)
  of "FROM":       some(ciFrom)
  of "HEALTHCHECK": some(ciHealthcheck)
  of "LABEL":      some(ciLabel)
  of "MAINTAINER": some(ciMaintainer)
  of "ONBUILD":    some(ciOnbuild)
  of "RUN":        some(ciRun)
  of "SHELL":      some(ciShell)
  of "STOPSIGNAL": some(ciStopsignal)
  of "USER":       some(ciUser)
  of "VOLUME":     some(ciVolume)
  of "WORKDIR":    some(ciWorkdir)
  else:             none(ContainerInstruction)

proc addIssue(issues: var seq[ContainerfileIssue],
              kind: ContainerfileIssueKind,
              instruction: Option[ContainerInstruction] =
                none(ContainerInstruction),
              line: Option[int] = none(int)) =
  issues.add(ContainerfileIssue(
    kind:        kind,
    instruction: instruction,
    line:        line,
  ))

proc parseAndEval(s:      Stream,
                  args:   Table[string, string],
                  errors: var seq[string],
                  issues: var seq[ContainerfileIssue]):
                 (DockerParse, seq[InfoBase]) =
  ## This function parses the Dockerfile, but also will apply variable
  ## substitutions, "evaluating" the docker file.
  ##
  ## It does not extract any specific information from it, just returns
  ## raw info.

  var
    parse        = s.baseDockerParse()
    scope        = parse
    stages: Table[string, DockerParse]
    gotFirstFrom = false
    res: seq[InfoBase] = @[]

  parse.inArgs = args
  for key in ["BUILDPLATFORM", "BUILDOS", "BUILDARCH", "BUILDVARIANT",
              "TARGETPLATFORM", "TARGETOS", "TARGETARCH", "TARGETVARIANT"]:
    if key in args:
      parse.args[key] = args[key]
  for tok in parse.tokens:
    let tokenErrorCount = len(errors)
    if len(tok.errors) != 0:
      errors &= tok.errors
    if len(errors) > tokenErrorCount:
      let instruction =
        if tok.kind == tltCommand: containerInstruction(tok.cmd.name)
        else: none(ContainerInstruction)
      issues.addIssue(cfikSyntax, instruction, some(tok.startLine + 1))

    if tok.kind != tltCommand: continue

    let cmd = tok.cmd
    let commandErrorCount = len(errors)
    if len(cmd.errors) == 0:
      errors &= cmd.errors
    case cmd.name
    of "RUN":
      firstFromCheck()
      res.add(scope.parseRun(cmd))
    of "ARG":
      scope.parseArg(cmd, parse.args)
    of "ENV":
      firstFromCheck()
      errors &= scope.parseEnv(cmd)
    of "FROM":
      gotFirstFrom = true
      let item = parse.parseFrom(cmd)
      res.add(item)
      # FROM uses global arguments. Each stage inherits its parent's ENV and
      # ARG values, while an external base supplies an unknown environment.
      var fromErrors: seq[string]
      let image = parse.evalOrReturnEmptyString(item.image, fromErrors)
      scope = DockerParse(currentEscape: parse.currentEscape, inArgs: args)
      if image.toLowerAscii() in stages:
        let parent = stages[image.toLowerAscii()]
        scope.args = parent.args
        scope.envs = parent.envs
        scope.baseDependentEnvs = parent.baseDependentEnvs
      if item.asArg.isSome():
        let alias = parse.evalOrReturnEmptyString(item.asArg, fromErrors)
        stages[alias.toLowerAscii()] = scope
    of "SHELL":
      firstFromCheck()
      res.add(parse.parseShell(cmd))
    of "LABEL":
      firstFromCheck()
      res.add(scope.parseLabel(cmd))
    of "ENTRYPOINT":
      firstFromCheck()
      res.add(parse.parseEntryPoint(cmd))
    of "CMD":
      firstFromCheck()
      res.add(parse.parseCmd(cmd))
    of "USER":
      firstFromCheck()
      res.add(parse.parseUserInfo(cmd))
    of "ONBUILD":
      firstFromCheck()
      res.add(parse.parseOnBuild(cmd))
    of "ADD":
      firstFromCheck()
      res.add(parseAddOrCopy[AddInfo](scope, cmd))
    of "COPY":
      firstFromCheck()
      let copy = parseAddOrCopy[CopyInfo](scope, cmd)
      if "--from" in copy.flags:
        var fromErrors: seq[string]
        scope.inBaseEnvScope:
          let source = scope.evalFlag(copy.flags["--from"], fromErrors)
          copy.unknownFrom = scope.sawBaseEnv or fromErrors.len > 0 or source == ""
          if not copy.unknownFrom:
            copy.frm = source
      res.add(copy)
    else:
      firstFromCheck()

    if len(errors) > commandErrorCount:
      issues.addIssue(cfikSyntax, containerInstruction(cmd.name),
                      some(cmd.startLine + 1))

  return (parse, res)

proc evalAndExtractDockerfile*(ctx: DockerInvocation, args: Table[string, string]) =
  var
    errors: seq[string]
    issues: seq[ContainerfileIssue]

  if ctx.inDockerFile == "":
    error("docker: unable to locate a valid Dockerfile")
    raise newException(ValueError, "No Dockerfile")

  let
    stream        = newStringStream(ctx.inDockerFile)
    (parse, cmds) = stream.parseAndEval(args, errors, issues)

  stream.close()
  var
    labels = initOrderedTable[string, string]()
    section: DockerFileSection

  # Note: we currently aren't using this rn.
  ctx.dfSectionAliases = OrderedTable[string, DockerFileSection]()

  for obj in cmds:
    if obj of FromInfo:
      let item = FromInfo(obj)
      # We're entering a new section, so finalize the old one first.
      if section != nil:
        # last section ends when new one begins
        section.endLine = item.startLine - 1

      let image = parse.evalOrReturnEmptyString(item.image, errors)
      if image == "":
        raise newException(ValueError, "Could not eval image")
      let parsedImage = parseImage(image, defaultTag = "")
      section = DockerFileSection(
        startLine:  item.startLine,
        endLine:    item.endLine,
        fromInfo:   item,
        image:      parsedImage,
        foundImage: parsedImage,
      )
      if section.image.repo == "":
        raise newException(ValueError, "Could not eval image")
      # https://github.com/moby/buildkit/blob/master/frontend/dockerfile/dockerfile2llb/convert.go
      # addState links a stage to its base only by names registered so far,
      # compared case-insensitively like stage names
      section.parent = ctx.dfSectionAliases.getOrDefault(image.toLowerAscii(), nil)
      if item.asArg.isSome():
        section.alias = parse.evalOrReturnEmptyString(item.asArg, errors)
        if section.alias == "":
          raise newException(ValueError, "Could not eval image alias")

      ctx.dfSections.add(section)
      if section.alias != "":
          ctx.dfSectionAliases[section.alias.toLowerAscii()] = section

      if "--platform" in item.flags:
        let platform = parse.evalFlag(item.flags["--platform"], errors)
        if platform == "":
          raise newException(ValueError, "Could not eval image plaform")
        section.platform = parseDockerPlatform(platform)

    elif obj of EntryPointInfo:
      section.entrypoint = EntryPointInfo(obj)
    elif obj of CmdInfo:
      section.cmd = CmdInfo(obj)
    elif obj of ShellInfo:
      section.shell = ShellInfo(obj)
    elif obj of UserInfo:
      section.lastUser = UserInfo(obj)
    elif obj of LabelInfo:
      for k, v in LabelInfo(obj).labels:
        labels[k] = v
    elif obj of CopyInfo:
      section.copies.add(CopyInfo(obj))
    elif obj of RunInfo:
      let run = RunInfo(obj)
      if run.error != "" or run.unknownMount:
        section.unknownMount = true
      section.mounts.add(run.mounts)

    # TODO: when we support CopyInfo, we need to add a case for it here
    # to save the source location as a hint for where to look for git info

  if section != nil:
    # last section endLine is the last line
    section.endLine = len(parse.sourceLines) - 1

  # might have had errors walking the Dockerfile commands
  for err in errors:
    error("docker: " & ctx.dockerFileLoc & ": " & err)

  # Command line flags replace what's in the docker file if there's a key
  # collision, so we don't add them in.
  for k, v in labels:
    if k notin ctx.foundLabels:
      ctx.foundLabels[k] = v

  if len(ctx.foundLabels) != 0:
    trace("docker: found labels: " & $(ctx.foundLabels))

  for k, v in parse.directives.pairs():
    ctx.dfDirectives[k] = v.rawArg

  if section == nil:
    raise newException(
      ValueError,
      "Did not find any build sections in Dockerfile (no FROM directive)"
    )

proc platformOrDefault*(self: DockerFileSection, default: DockerPlatform): DockerPlatform =
  if self.platform != nil:
    return self.platform
  return default

proc platformsOrDefault*(self: DockerFileSection, default: seq[DockerPlatform]): seq[DockerPlatform] =
  if self.platform != nil:
    return @[self.platform]
  return default

proc asFrom*(self: DockerFileSection): string =
  result = "FROM "
  if self.platform != nil:
    result &= "--platform=" & $self.platform & " "
  result &= $self.image
  if self.alias != "":
    result &= " AS " & self.alias

proc getFirstDockerSection*(ctx: DockerInvocation): DockerFileSection =
  if len(ctx.dfSections) == 0:
    raise newException(ValueError, "there are no docker sections")
  return ctx.dfSections[0]

proc getLastDockerSection*(ctx: DockerInvocation): DockerFileSection =
  if len(ctx.dfSections) == 0:
    raise newException(ValueError, "there are no docker sections")
  return ctx.dfSections[^1]

proc getTargetDockerSection*(ctx: DockerInvocation): DockerFileSection =
  ## get the target docker section which is to be built
  ## will either be the last section if no target is specified
  ## or appropriate section by its alias otherwise
  if ctx.foundTarget == "":
    if len(ctx.dfSections) == 0:
      raise newException(ValueError, "there are no docker sections")
    return ctx.dfSections[^1]
  else:
    if ctx.foundTarget.toLowerAscii() notin ctx.dfSectionAliases:
      raise newException(KeyError, ctx.foundTarget & ": is not found in Dockerfile")
    return ctx.dfSectionAliases[ctx.foundTarget.toLowerAscii()]

iterator getTargetDockerSections*(ctx: DockerInvocation, section: DockerFileSection): DockerFileSection =
  ## iterator for all chain of docker sections used to build section
  ## last section is the base section which will pull an external image
  var s = section
  yield s
  while s.parent != nil:
    s = s.parent
    yield s

iterator getTargetDockerSections*(ctx: DockerInvocation): DockerFileSection =
  ## iterator for all chain of docker sections used to build target section
  ## last section is the base section which will pull an external image
  for s in ctx.getTargetDockerSections(ctx.getTargetDockerSection()):
    yield s

iterator getBaseDockerSections*(ctx: DockerInvocation, section: DockerFileSection): DockerFileSection =
  ## iterator for all chain of docker sections used to build section
  ## first section is the base section and last it the actual target section
  for s in ctx.getTargetDockerSections(section).toSeq().reversed():
    yield s

iterator getBaseDockerSections*(ctx: DockerInvocation): DockerFileSection =
  ## iterator for all chain of docker sections used to build target section
  ## first section is the base section and last it the actual target section
  for s in ctx.getBaseDockerSections(ctx.getTargetDockerSection()):
    yield s

proc getBaseDockerSection*(ctx: DockerInvocation, section: DockerFileSection):  DockerFileSection =
  ## get dockerfile section which defines base image
  ## which is to be pulled from the registry
  ## (not another section in dockerfile)
  for s in ctx.getBaseDockerSections(section):
    return s

proc getBaseDockerSection*(ctx: DockerInvocation):  DockerFileSection =
  ## get dockerfile section which defines base image
  ## which is to be pulled from the registry
  ## (not another section in dockerfile)
  for s in ctx.getBaseDockerSections():
    return s

iterator getBasesDockerSections*(ctx: DockerInvocation): DockerFileSection =
  ## iterator to get only bases across all sections of dockerfile
  var seen = newSeq[DockerFileSection]()
  for s in ctx.dfSections:
    let base = ctx.getBaseDockerSection(s)
    if base notin seen:
      seen.add(base)
      yield base

proc isDockerStageIndex*(name: string, count: int): bool =
  ## A numeric image name need not fit in a machine integer. Only parse
  ## values small enough to name a stage, without overflowing.
  if name.len == 0 or count <= 0:
    return false
  var value = 0
  for c in name:
    if c notin {'0'..'9'}:
      return false
    let digit = ord(c) - ord('0')
    if value > (count - 1) div 10 or
        (value == (count - 1) div 10 and digit > (count - 1) mod 10):
      return false
    value = value * 10 + digit
  return true

proc stageByName*(ctx: DockerInvocation, name: string): DockerFileSection =
  ## stage names are case-insensitive; nil when no stage has this name
  ctx.dfSectionAliases.getOrDefault(name.toLowerAscii(), nil)

proc contextKey(name: string): string =
  ## BuildKit looks up named contexts by the familiar reference without ":latest"
  ## https://github.com/moby/buildkit/blob/master/frontend/dockerui/context.go (Client.NamedContext)
  if name.toLowerAscii() in ["scratch", "context"]:
    return ""
  try:
    let image = parseImage(name, defaultTag = "")
    if image.repo == "":
      return ""
    result = image.familiar()
    result.removeSuffix(":latest")
  except CatchableError:
    return ""

proc isDigestSuffix(afterAt: string): bool =
  for algo in ["sha256:", "sha512:", "sha384:", "blake3:"]:
    if afterAt.startsWith(algo):
      return true
  return false

proc sanitizeContextRef*(value: string): string =
  ## Strip URL userinfo (`user:pass@`) and query strings (`?token=...`) from
  ## named build-context references while preserving local paths, digest-pinned
  ## image refs (`docker-image://alpine@sha256:...`), and git `#ref:subdir`
  ## fragments.
  result = value
  let scheme = result.find("://")
  if scheme >= 0:
    let
      start = scheme + 3
      slash = result.find('/', start)
      qmark = result.find('?', start)
      hash  = result.find('#', start)
    var authEnd = len(result)
    for pos in [slash, qmark, hash]:
      if pos >= 0 and pos < authEnd:
        authEnd = pos
    let authority = result[start ..< authEnd]
    var at = authority.rfind('@')
    # Single-segment digest-pinned image refs like `docker-image://alpine@sha256:...`
    # have no `/` before `@sha256:`; do not mistake the digest separator for userinfo.
    if at >= 0 and isDigestSuffix(authority[at + 1 .. ^1]):
      at = authority[0 ..< at].rfind('@')
    if at >= 0:
      result = result[0 ..< start] & result[start + at + 1 .. ^1]
    let q = result.find('?')
    if q >= 0:
      let h = result.find('#', q)
      if h >= 0:
        result = result[0 ..< q] & result[h .. ^1]
      else:
        result = result[0 ..< q]

const
  imageContextPrefixes = [
    "docker-image://",
    "container-image://",
    "docker://",
  ]
  localUrlContextPrefixes = [
    "http://",
    "https://",
    "git://",
    "ssh://",
  ]
  unresolvedContextPrefixes = [
    "oci-layout://",
    "target:",
    "oci-archive:",
    "docker-archive:",
    "containers-storage:",
    "docker-daemon:",
    "oci:",
    "dir:",
  ]

proc namedContext*(ctx: DockerInvocation, name: string): Option[NamedContext] =
  ## Never raises: unsupported context values are reported as unresolved
  ## so callers outside the policy error boundary stay safe.
  if ctx.foundExtraContexts == nil or name == "":
    return none(NamedContext)
  let key = contextKey(name)
  if key == "":
    return none(NamedContext)
  for k, value in ctx.foundExtraContexts:
    # BuildKit also accepts platform-specific "<name>::<platform>" keys
    if k != key and not k.startsWith(key & "::"):
      continue
    var context = NamedContext(name: k, value: value, kind: nckLocal)
    var matchedImage = false
    for prefix in imageContextPrefixes:
      if value.startsWith(prefix):
        matchedImage = true
        try:
          context.image = parseImage(value[prefix.len .. ^1], defaultTag = "")
          context.kind = if context.image.repo == "": nckUnresolved else: nckImage
        except CatchableError:
          context.kind = nckUnresolved
        break
    if not matchedImage:
      var isLocalUrl = false
      for prefix in localUrlContextPrefixes:
        if value.startsWith(prefix):
          isLocalUrl = true
          break
      if not isLocalUrl:
        var unresolved = "://" in value
        if not unresolved:
          for prefix in unresolvedContextPrefixes:
            if value.startsWith(prefix):
              unresolved = true
              break
        if unresolved:
          context.kind = nckUnresolved
    return some(context)
  return none(NamedContext)

proc hasNamedContext*(ctx: DockerInvocation, name: string): bool =
  ctx.namedContext(name).isSome()

proc stageContext*(ctx: DockerInvocation, section: DockerFileSection): Option[NamedContext] =
  ## A context named after a stage replaces that stage entirely, otherwise a
  ## context named after the FROM image replaces the image.
  if section.alias != "":
    result = ctx.namedContext(section.alias)
    if result.isSome():
      return
  if section.parent == nil:
    return ctx.namedContext($section.foundImage)

proc copyStage*(ctx: DockerInvocation, frm: string): DockerFileSection =
  ## COPY --from resolves stage names and indexes before named contexts
  result = ctx.stageByName(frm)
  if result == nil and isDockerStageIndex(frm, len(ctx.dfSections)):
    result = ctx.dfSections[parseInt(frm)]

proc stageDependencies(ctx: DockerInvocation, section: DockerFileSection): seq[DockerFileSection] =
  if section.parent != nil:
    result.add(section.parent)
  for frm in section.copies.mapIt(it.frm) & section.mounts:
    if frm != "":
      let stage = ctx.copyStage(frm)
      if stage != nil:
        result.add(stage)

proc builtDockerSections*(ctx: DockerInvocation, allStages = false): seq[DockerFileSection] =
  ## Stages BuildKit builds for the target, in Dockerfile order: those reachable
  ## through FROM, COPY --from and RUN --mount=from. When `allStages` is true
  ## (legacy Docker builder or Buildah `--skip-unused-stages=false`), every
  ## stage up to and including the selected target is built.
  ## https://docs.docker.com/build/building/multi-stage/#differences-between-legacy-builder-and-buildkit
  if len(ctx.dfSections) == 0:
    return @[]
  let target = ctx.getTargetDockerSection()
  let targetIdx = ctx.dfSections.find(target)
  let targetSections = if targetIdx >= 0: ctx.dfSections[0 .. targetIdx]
                       else: ctx.dfSections
  if allStages:
    return targetSections
  var
    seen:    seq[DockerFileSection]
    pending = @[target]
  while len(pending) > 0:
    let s = pending.pop()
    if s in seen:
      continue
    seen.add(s)
    if s.alias != "" and ctx.hasNamedContext(s.alias):
      continue # the context replaces the whole stage, including its instructions
    if s.unknownMount or s.copies.anyIt(it.unknownFrom):
      return targetSections # cannot tell what else it uses up to target
    pending.add(ctx.stageDependencies(s))
  return ctx.dfSections.filterIt(it in seen)

type BaseImageInfo = object
  image:   DockerImage
  context: Option[NamedContext]

proc baseImageInfo(ctx: DockerInvocation, section: DockerFileSection): BaseImageInfo =
  ## the external image a stage ultimately builds on
  var s = section
  while true:
    let context = ctx.stageContext(s)
    if context.isSome():
      result.context = context
      # local directories are filesystem bases rather than images
      result.image =
        case context.get().kind
        of nckImage: context.get().image
        of nckLocal: parseImage("scratch")
        of nckUnresolved: ("", "", "")
      return
    if s.parent == nil:
      result.image = s.image
      return
    s = s.parent

proc addImageFields(fields: ChalkDict, image: DockerImage, context: Option[NamedContext]) =
  if context.isSome():
    fields["named_context"] = pack(sanitizeContextRef(context.get().value))
  if not image.exists():
    # unresolved context: there is no image identity to record
    fields["uri"] = pack("")
    return
  fields["uri"]      = pack($image)
  fields["repo"]     = pack(image.repo)
  if image.registry != "":
    fields["registry"] = pack(image.registry)
  fields["name"]     = pack(image.name)
  if image.tag != "":
    fields["tag"]    = pack(image.tag)
  if image.digest != "":
    fields["digest"] = pack(image.digest)

proc formatBaseImage(ctx: DockerInvocation, section: DockerFileSection, built: bool): ChalkDict =
  let
    base = ctx.getBaseDockerSection(section)
    info = ctx.baseImageInfo(section)
  result = ChalkDict()
  # lets consumers tell these marks apart from ones that predate named context metadata
  result["named_contexts"] = pack("resolved")
  result["built"]          = pack($built)
  result["from"]     = pack($section.image)
  result.addImageFields(info.image, info.context)
  if base.chalk != nil:
    let
      config   = unpack[string](base.chalk.collectedData.getOrDefault("_IMAGE_CONFIG_DIGEST", pack("")))
      metadata = unpack[string](base.chalk.collectedData.getOrDefault("_METADATA_ID", pack("")))
    if config != "":
      result["config_digest"] = pack(config)
    if metadata != "":
      result["metadata_id"]   = pack(metadata)
  if info.context.isNone() and base.altDigests.len > 0:
    result["alt_digests"] = pack(base.altDigests)

proc stageDictKey*(sections: seq[DockerFileSection], idx: int): string =
  let alias = sections[idx].alias
  if alias != "":
    return alias
  var lastUnnamed = -1
  for i, s in sections:
    if s.alias == "":
      lastUnnamed = i
  if idx == lastUnnamed:
    return ""
  return $idx

proc formatBaseImages*(ctx: DockerInvocation, allStages = false): ChalkDict =
  result = ChalkDict()
  let built = ctx.builtDockerSections(allStages)
  for idx, section in ctx.dfSections:
    let key = stageDictKey(ctx.dfSections, idx)
    result[key] = pack(ctx.formatBaseImage(section, section in built))

proc formatCopyImage(ctx: DockerInvocation, frm: string): ChalkDict =
  result = ChalkDict()
  let stage = ctx.copyStage(frm)
  if stage != nil:
    let info = ctx.baseImageInfo(stage)
    result.addImageFields(info.image, info.context)
  else:
    let context = ctx.namedContext(frm)
    let image =
      if context.isSome(): (if context.get().kind == nckImage: context.get().image else: ("", "", ""))
      else: parseImage(frm, defaultTag = "")
    result.addImageFields(image, context)
  result["from"] = pack(frm)
  if stage != nil:
    result["from_stage"] = pack(true)

proc copiesFromImage(ctx: DockerInvocation, frm: string): bool =
  ## false for local directory contexts, which are not images
  if frm == "":
    return false
  if ctx.copyStage(frm) != nil:
    return true
  let context = ctx.namedContext(frm)
  return context.isNone() or context.get().kind != nckLocal

proc formatCopyImages*(ctx: DockerInvocation): ChalkDict =
  ## RUN --mount=from= sources are recorded too, as push checks them like COPY --from
  result = ChalkDict()
  for idx, section in ctx.dfSections:
    if section.alias != "" and ctx.hasNamedContext(section.alias):
      continue
    var copies: seq[ChalkDict] = @[]
    for copy in section.copies:
      if copy.unknownFrom:
        let item = ChalkDict()
        item["unknown_from"] = pack(true)
        copies.add(item)
        continue
      if not ctx.copiesFromImage(copy.frm):
        continue
      let item = ctx.formatCopyImage(copy.frm)
      item["src"]  = pack(copy.rawSrc)
      item["dest"] = pack(copy.rawDst)
      copies.add(item)
    if section.unknownMount:
      let item = ChalkDict()
      item["unknown_from"] = pack(true)
      item["mount"] = pack(true)
      copies.add(item)
    for frm in section.mounts:
      if not ctx.copiesFromImage(frm):
        continue
      let item = ctx.formatCopyImage(frm)
      item["mount"] = pack(true)
      copies.add(item)
    if len(copies) > 0:
      result[stageDictKey(ctx.dfSections, idx)] = pack(copies)

let defaultShellJson* = `%*`(["/bin/sh", "-c"])

type
  StartupValueKind* = enum
    svInherited,
    svAbsent,
    svExec,
    svShell

  StartupValue* = object
    ## A symbolic ENTRYPOINT or CMD while the Containerfile is being parsed.
    ## Inherited values are filled from the external root image by the Podman
    ## startup planner. Absent is distinct because a stage-local ENTRYPOINT can
    ## clear an inherited CMD before that image is inspected.
    case kind*: StartupValueKind
    of svExec:
      argv*: JsonNode
    of svShell:
      command*: string
    of svInherited, svAbsent:
      discard

  SourceInterval* = object
    ## A half-open byte interval in the original Containerfile.
    start*: int
    stop*:  int

  FinalExecConfig* = object
    ## Symbolic startup configuration for the selected Containerfile stage.
    entrypoint*:          StartupValue
    cmd*:                 StartupValue
    stageAliases*:        HashSet[string]
    stageAlias*:          string  ## selected stage alias; empty if unnamed
    rootImage*:           string  ## external root image
    cmdInFinal*:          bool    ## CMD was declared in the selected stage
    fromPlatform*:        DeclaredPlatform
    rootFromPlatform*:    DeclaredPlatform
    injectAt*:            Option[int] ## next FROM byte offset; none appends
    chainRefs*:           seq[string] ## FROM operands from external root through selected stage
    rootImageSpan*:       Option[SourceInterval]
    stageImageSpans*:     seq[Option[SourceInterval]] ## literal FROM operands in source order
    effectiveStageCount*: int ## stages through the selected target

proc hasVariableSubstitution(tokens: seq[LineToken]): bool =
  for token in tokens:
    if len(token.varSubs) > 0:
      return true
  return false

proc declaredFromPlatform(parse: DockerParse,
                          item: FromInfo): DeclaredPlatform =
  if "--platform" notin item.flags:
    return DeclaredPlatform(kind: dpkAbsent)
  let flag = item.flags["--platform"]
  # Podman resolves FROM with global build arguments and automatic values such
  # as TARGETPLATFORM and BUILDPLATFORM. This parser also carries the Chalk
  # process environment plus later ENV and stage-local ARG values, so a
  # substituted flag cannot establish Podman's platform choice here.
  if not flag.valid or hasVariableSubstitution(flag.argtoks):
    return DeclaredPlatform(kind: dpkUnresolved)
  var platformErrors: seq[string] = @[]
  let value = parse.evalFlag(flag, platformErrors)
  if len(platformErrors) > 0 or value == "" or "$" in value:
    return DeclaredPlatform(kind: dpkUnresolved)
  return parseDeclaredPlatform(value)

proc stageReferencePlatform(stage,
                            flag: DeclaredPlatform): DeclaredPlatform =
  ## A FROM flag on a stage reference cannot change the stage's contents. A
  ## conflicting or unresolved flag makes the final platform uncertain, while
  ## a matching flag preserves the fact established when the stage was built.
  case flag.kind
  of dpkAbsent:
    return stage
  of dpkUnresolved:
    return DeclaredPlatform(kind: dpkUnresolved)
  of dpkRequested:
    # parseDeclaredPlatform never returns this kind for a FROM flag.
    return DeclaredPlatform(kind: dpkUnresolved)
  of dpkKnown:
    case stage.kind
    of dpkAbsent:
      return DeclaredPlatform(kind: dpkRequested,
                              platform: flag.platform)
    of dpkUnresolved:
      return DeclaredPlatform(kind: dpkUnresolved)
    of dpkKnown, dpkRequested:
      if stage.platform == flag.platform:
        return stage
      return DeclaredPlatform(kind: dpkUnresolved)

proc jsonHasSubstitution(node: JsonNode): bool =
  if node == nil:
    return false
  case node.kind
  of JString:
    return "$" in node.getStr()
  of JArray:
    for item in node:
      if jsonHasSubstitution(item):
        return true
    return false
  of JObject:
    for _, item in node:
      if jsonHasSubstitution(item):
        return true
    return false
  else:
    return true

proc jsonArrayOfStrings(node: JsonNode): bool =
  if node == nil or node.kind != JArray:
    return false
  for item in node:
    if item.kind != JString:
      return false
  return true

type StageExec = object
  ## Per-stage accumulator while walking the Containerfile.
  entrypoint:       StartupValue
  entrypointLine:   Option[int]
  cmd:              StartupValue
  cmdLine:          Option[int]
  cmdHere:          bool
  rootImage:        string
  rootFromPlatform: DeclaredPlatform
  rootImageSpan:    Option[SourceInterval]
  rootImageLine:    Option[int]
  fromPlatform:     DeclaredPlatform
  chain:            seq[string]

proc lineStartOffsets(contents: string): seq[int] =
  result = @[0]
  var i = 0
  while i < len(contents):
    if contents[i] == '\r':
      inc i
      if i < len(contents) and contents[i] == '\n':
        inc i
      result.add(i)
    elif contents[i] == '\n':
      inc i
      result.add(i)
    else:
      inc i

proc commandArgumentRuneOffset(line: string): Option[int] =
  let runes = line.toRunes()
  var i = 0
  while i < len(runes) and runes[i].isWhiteSpace():
    inc i
  while i < len(runes) and not runes[i].isWhiteSpace():
    inc i
  while i < len(runes) and runes[i].isWhiteSpace():
    inc i
  if i >= len(runes):
    return none(int)
  return some(i)

proc literalImageSpan(contents: string, offsets: seq[int], parse: DockerParse,
                      item: FromInfo, image: string): Option[SourceInterval] =
  if item.startLine != item.endLine or item.image.isNone():
    return none(SourceInterval)
  let tokens = item.image.get()
  if len(tokens) == 0:
    return none(SourceInterval)
  for token in tokens:
    if token.line != item.startLine or token.error != "" or
        token.quoteType.isSome() or len(token.varSubs) > 0:
      return none(SourceInterval)
  let argStart = commandArgumentRuneOffset(parse.sourceLines[item.startLine])
  if argStart.isNone():
    return none(SourceInterval)
  let
    firstRune = argStart.get() + tokens[0].startix
    lastRune = argStart.get() + tokens[^1].endix
    line = parse.sourceLines[item.startLine]
  if firstRune < 0 or lastRune <= firstRune or lastRune > line.runeLen():
    return none(SourceInterval)
  let
    lineStart = line.runeOffset(firstRune)
    lineStop =
      if lastRune == line.runeLen(): len(line)
      else: line.runeOffset(lastRune)
  if lineStart < 0 or lineStop < 0:
    return none(SourceInterval)
  let
    start = offsets[item.startLine] + lineStart
    stop = offsets[item.startLine] + lineStop
  if stop > len(contents) or contents[start ..< stop] != image:
    return none(SourceInterval)
  return some(SourceInterval(start: start, stop: stop))

proc isNumericTarget(value: string): bool =
  if value == "":
    return false
  for c in value:
    if c notin {'0' .. '9'}:
      return false
  return true

proc fromFollowsContinuation(lines: seq[string], fromLine: int,
                             escape: string): bool =
  var i = fromLine - 1
  while i >= 0:
    let raw = lines[i]
    var endix = len(raw)
    while endix > 0 and raw[endix - 1] in {' ', '\t'}:
      dec endix
    let stripped = unicode.strip(raw)
    if stripped == "":
      dec i
      continue
    if stripped[0] == '#':
      dec i
      continue
    return raw[0 ..< endix].endsWith(escape)
  return false

proc targetAliasUnavailable(target: string, aliases: HashSet[string],
                            counts: Table[string, int]): bool =
  if isNumericTarget(target) or counts.getOrDefault(target) != 1:
    return true
  for alias in aliases:
    if alias != target and cmpIgnoreCase(alias, target) == 0:
      return true
  return false

proc parsedStartupValue(json: JsonNode, str: string): StartupValue =
  if json != nil:
    return StartupValue(kind: svExec, argv: json)
  if str != "":
    return StartupValue(kind: svShell, command: str)
  return StartupValue(kind: svAbsent)

proc validateStartupValue(value: StartupValue, what: string,
                          instruction: ContainerInstruction,
                          line: Option[int], errors: var seq[string],
                          issues: var seq[ContainerfileIssue]) =
  case value.kind
  of svExec:
    if not jsonArrayOfStrings(value.argv) or len(value.argv) == 0:
      errors.add(what & " must be a nonempty JSON array of strings")
      issues.addIssue(cfikUnsupportedForm, some(instruction), line)
    elif jsonHasSubstitution(value.argv):
      errors.add(what & " is variable-dependent")
      issues.addIssue(cfikVariableDependent, some(instruction), line)
    elif unicode.strip(value.argv[0].getStr()) == "":
      errors.add(what & " executable is empty")
      issues.addIssue(cfikUnsupportedForm, some(instruction), line)
  of svShell:
    if "$" in value.command:
      errors.add(what & " is variable-dependent")
      issues.addIssue(cfikVariableDependent, some(instruction), line)
  of svInherited, svAbsent:
    discard

proc firstContainerfileIssue(issues: seq[ContainerfileIssue]):
                            Option[ContainerfileIssue] =
  var best = -1
  for i, issue in issues:
    if issue.line.isNone():
      continue
    if best < 0 or issue.line.get() < issues[best].line.get():
      best = i
  if best >= 0:
    return some(issues[best])
  if len(issues) > 0:
    return some(issues[0])
  return none(ContainerfileIssue)

proc firstHeredocLine(contents: string): Option[int] =
  # Refuse embedded bodies before the line parser can interpret their contents.
  var continued = false
  var acceptsHeredoc = false
  var lineNumber = 0
  for physicalLine in contents.split('\n'):
    inc lineNumber
    var line = unicode.strip(physicalLine)
    if lineNumber == 1 and line.startsWith("\xEF\xBB\xBF"):
      line = unicode.strip(line[3 .. ^1])
    if line.len == 0 or line.startsWith("#"):
      continue
    var arguments = line
    if not continued:
      let (instruction, rest) = topLevelCmdParse(line)
      arguments = rest
      acceptsHeredoc = instruction in ["RUN", "COPY", "ADD"]
      if instruction == "ONBUILD":
        let (nested, nestedRest) = topLevelCmdParse(rest)
        arguments = nestedRest
        acceptsHeredoc = nested in ["RUN", "COPY", "ADD"]
    var quote = '\0'
    var escaped = false
    var i = 0
    while acceptsHeredoc and i < arguments.len:
      let c = arguments[i]
      if escaped:
        escaped = false
      elif c == '\\' and quote != '\'':
        escaped = true
      elif quote != '\0':
        if c == quote:
          quote = '\0'
      elif c in {'\'', '"'}:
        quote = c
      elif c == '<' and i + 1 < arguments.len and arguments[i + 1] == '<':
        return some(lineNumber)
      inc i
    var trailingSlashes = 0
    var last = line.len - 1
    while last >= 0 and line[last] == '\\':
      inc trailingSlashes
      dec last
    continued = trailingSlashes mod 2 == 1
  return none(int)

proc firstEscapeDirectiveLine(contents: string): Option[int] =
  # Escape directives change continuation boundaries. Defer the whole recipe
  # before the line parser can interpret a continued heredoc body as startup.
  var lineNumber = 0
  for physicalLine in contents.splitLines():
    inc lineNumber
    var line = unicode.strip(physicalLine)
    if lineNumber == 1 and line.startsWith("\xEF\xBB\xBF"):
      line = unicode.strip(line[3 .. ^1])
    if not line.startsWith("#"):
      continue
    let declaration = line[1 .. ^1]
    let equalsAt = declaration.find('=')
    if equalsAt >= 0 and
        unicode.strip(declaration[0 ..< equalsAt]).toLowerAscii() == "escape":
      return some(lineNumber)
  return none(int)

proc getFinalExecConfig*(contents: string, target = ""): tuple[
    config: Option[FinalExecConfig],
    errors: seq[string],
    issue: Option[ContainerfileIssue]] =
  let heredocLine = firstHeredocLine(contents)
  if heredocLine.isSome():
    return (none(FinalExecConfig), @["heredoc is unsupported"],
            some(ContainerfileIssue(kind: cfikUnsupportedForm,
                                    instruction: none(ContainerInstruction),
                                    line: heredocLine)))
  let escapeLine = firstEscapeDirectiveLine(contents)
  if escapeLine.isSome():
    return (none(FinalExecConfig), @["escape directive is unsupported"],
            some(ContainerfileIssue(kind: cfikUnsupportedForm,
                                    instruction: none(ContainerInstruction),
                                    line: escapeLine)))
  var
    errors: seq[string] = @[]
    issues: seq[ContainerfileIssue]
  let stream = newStringStream(contents)
  let (parse, cmds) = stream.parseAndEval(initTable[string, string](), errors,
                                          issues)
  stream.close()

  let
    offsets = lineStartOffsets(contents)
    selectingTarget = target != ""

  var
    aliases    = initHashSet[string]()
    aliasCount = initTable[string, int]()
    stages     = initTable[string, StageExec]()
    cur        = StageExec()
    curAlias   = ""
    sawFrom    = false
    selected           = StageExec()
    selectedAlias      = ""
    selectedInject     = none(int)
    stageImageSpans: seq[Option[SourceInterval]]
    selectedStageCount = 0
    selectedFound      = false
    stageCount         = 0

  proc closeStage(nextFromLine: Option[int]) =
    if selectingTarget and curAlias == target:
      selected = cur
      selectedAlias = curAlias
      if nextFromLine.isSome():
        selectedInject = some(offsets[nextFromLine.get()])
      else:
        selectedInject = none(int)
      selectedStageCount = stageCount
      selectedFound = true
    if curAlias != "":
      stages[curAlias] = cur

  for obj in cmds:
    if obj.error != "":
      errors.add(obj.error)
      let instruction =
        if obj of FromInfo:       some(ciFrom)
        elif obj of ShellInfo:    some(ciShell)
        elif obj of EntryPointInfo: some(ciEntrypoint)
        elif obj of CmdInfo:      some(ciCmd)
        elif obj of LabelInfo:    some(ciLabel)
        elif obj of AddInfo:      some(ciAdd)
        elif obj of CopyInfo:     some(ciCopy)
        elif obj of UserInfo:     some(ciUser)
        elif obj of OnBuildInfo:  some(ciOnbuild)
        else:                     none(ContainerInstruction)
      issues.addIssue(cfikSyntax, instruction, some(obj.startLine + 1))

    if obj of FromInfo:
      let item = FromInfo(obj)
      if selectingTarget and
          fromFollowsContinuation(parse.sourceLines, item.startLine, "\\"):
        errors.add("FROM continues from the previous instruction")
        issues.addIssue(cfikUnsupportedForm, some(ciFrom),
                        some(item.startLine + 1))
      # close out the stage we were in so a later FROM can name it
      if sawFrom:
        closeStage(some(item.startLine))
      sawFrom  = true
      inc stageCount
      curAlias = ""
      if item.asArg.isSome():
        let tok = item.asArg.get()
        if len(tok.varSubs) > 0 or tok.error != "":
          errors.add("stage alias is variable-dependent")
          issues.addIssue(cfikVariableDependent, some(ciFrom),
                          some(item.startLine + 1))
        else:
          curAlias = tok.contents.join("")
          if curAlias != "":
            aliases.incl(curAlias)
            aliasCount[curAlias] = aliasCount.getOrDefault(curAlias) + 1
      let imageVariableDependent =
        item.image.isSome() and hasVariableSubstitution(item.image.get())
      var imageErrors: seq[string] = @[]
      let image = parse.evalOrReturnEmptyString(item.image, imageErrors)
      # Evaluation errors still reject malformed or unavailable values. A
      # successfully evaluated substituted token remains unresolved below
      # because this parser does not model Podman's global build arguments.
      if len(imageErrors) > 0:
        errors.add(imageErrors)
        issues.addIssue(cfikVariableDependent, some(ciFrom),
                        some(item.startLine + 1))
      let flagPlatform = parse.declaredFromPlatform(item)
      let imageSpan = literalImageSpan(contents, offsets, parse, item, image)
      stageImageSpans.add(imageSpan)
      if image == "":
        if not imageVariableDependent:
          errors.add("FROM image could not be evaluated")
          issues.addIssue(cfikUnsupportedForm, some(ciFrom),
                          some(item.startLine + 1))
        cur = StageExec(fromPlatform: flagPlatform)
      elif image in stages:
        cur         = stages[image]
        cur.cmdHere = false
        cur.chain.add(image)
        cur.fromPlatform = stageReferencePlatform(cur.fromPlatform,
                                                  flagPlatform)
      else:
        cur = StageExec(
          entrypoint:       StartupValue(kind: svInherited),
          entrypointLine:   none(int),
          cmd:              StartupValue(kind: svInherited),
          cmdLine:          none(int),
          rootImage:        image,
          rootFromPlatform: flagPlatform,
          rootImageSpan:    imageSpan,
          rootImageLine:    some(item.startLine + 1),
          fromPlatform:     flagPlatform,
          chain:            @[image],
        )
      if imageVariableDependent:
        # The evaluated token may name a different image or stage than Podman
        # uses. Preserve no root fact from that evaluation.
        cur.rootImage = ""
        cur.rootFromPlatform = DeclaredPlatform(kind: dpkUnresolved)
        cur.rootImageSpan = none(SourceInterval)
        cur.rootImageLine = none(int)
        cur.fromPlatform = DeclaredPlatform(kind: dpkUnresolved)
        cur.chain = @[]

    elif obj of EntryPointInfo:
      let item = EntryPointInfo(obj)
      if item.error == "":
        cur.entrypoint = parsedStartupValue(item.json, item.str)
        cur.entrypointLine = some(item.startLine + 1)
        # Buildah clears CMD only when this stage has not declared one. A CMD
        # earlier in the same stage survives; a CMD inherited through FROM does
        # not.
        if not cur.cmdHere:
          cur.cmd = StartupValue(kind: svAbsent)
          cur.cmdLine = none(int)

    elif obj of CmdInfo:
      let item = CmdInfo(obj)
      if item.error == "":
        cur.cmd = parsedStartupValue(item.json, item.str)
        cur.cmdLine = some(item.startLine + 1)
        # imagebuilder sets CmdSet only for a CMD with arguments. An empty CMD
        # does not make a later ENTRYPOINT preserve an inherited command, and
        # it does not undo CmdSet from an earlier nonempty CMD in this stage.
        if cur.cmd.kind == svShell or
            (cur.cmd.kind == svExec and len(cur.cmd.argv) > 0):
          cur.cmdHere = true

    elif obj of ShellInfo:
      let item = ShellInfo(obj)
      if item.error == "":
        if not jsonArrayOfStrings(item.json) or len(item.json) == 0:
          errors.add("SHELL must be a nonempty JSON array of strings")
          issues.addIssue(cfikUnsupportedForm, some(ciShell),
                          some(item.startLine + 1))
        elif unicode.strip(item.json[0].getStr()) == "":
          # A blank interpreter cannot produce a runnable entrypoint, and it
          # would only surface later as an empty --exec-command-name.
          errors.add("SHELL executable is empty")
          issues.addIssue(cfikUnsupportedForm, some(ciShell),
                          some(item.startLine + 1))
        else:
          discard

  if not sawFrom:
    errors.add("no FROM")
    issues.addIssue(cfikMissingFrom)
  elif selectingTarget:
    closeStage(none(int))
    if not selectedFound or
        targetAliasUnavailable(target, aliases, aliasCount):
      errors.add("target stage is unavailable")
      issues.addIssue(cfikTargetUnavailable)
  else:
    selected = cur
    selectedAlias = curAlias
    selectedInject = none(int)
    selectedStageCount = stageCount
    selectedFound = true

  # Only the selected stage's values are ever wrapped, so only those are
  # validated. Validating every stage as we walked rejected whole
  # Containerfiles over a malformed ENTRYPOINT in a throwaway builder stage
  # that gets discarded.
  if selectedFound:
    if selected.rootImage != "" and selected.rootImageSpan.isNone():
      errors.add("FROM image operand cannot be located exactly")
      issues.addIssue(cfikUnsupportedForm, some(ciFrom),
                      selected.rootImageLine)
    validateStartupValue(selected.entrypoint, "ENTRYPOINT", ciEntrypoint,
                         selected.entrypointLine, errors, issues)
    validateStartupValue(selected.cmd, "CMD", ciCmd, selected.cmdLine,
                         errors, issues)
  if len(errors) > 0:
    return (config: none(FinalExecConfig), errors: errors,
            issue: firstContainerfileIssue(issues))
  return (config: some(FinalExecConfig(
    entrypoint:          selected.entrypoint,
    cmd:                 selected.cmd,
    stageAliases:        aliases,
    stageAlias:          selectedAlias,
    rootImage:           selected.rootImage,
    cmdInFinal:          selected.cmdHere,
    fromPlatform:        selected.fromPlatform,
    rootFromPlatform:    selected.rootFromPlatform,
    injectAt:            selectedInject,
    chainRefs:           selected.chain,
    rootImageSpan:       selected.rootImageSpan,
    stageImageSpans:      stageImageSpans,
    effectiveStageCount: selectedStageCount,
  )), errors: errors, issue: none(ContainerfileIssue))
