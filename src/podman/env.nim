##
## Copyright (c) 2026, Crash Override, Inc.
##
## This file is part of Chalk
## (see https://crashoverride.com/docs/chalk)
##

## Pure environment sanitization helpers for Podman child commands.
## Kept free of `utils/exe` / `subscan` imports so policy and tool modules
## linked by standalone unit tests can sanitize Podman shell invocations
## without pulling in command entrypoints.
import std/[
  os,
  strutils,
]

var resolvedPodmanExePath* = ""

proc setResolvedPodmanExePath*(path: string) =
  resolvedPodmanExePath = path

proc tokenIsCuriosityMonitor(tok: string): bool =
  let slash = tok.rfind('/')
  let base = if slash >= 0: tok[slash + 1 .. ^1] else: tok
  return base == "co-monitor"

proc filterCuriosityPreload*(val: string): string =
  ## Strip `co-monitor` tokens from an `LD_PRELOAD` string (colon- or
  ## space-delimited), mirroring `filter_ld_preload_entry` in `run.c`.
  var kept: seq[string]
  var i = 0
  while i < len(val):
    while i < len(val) and val[i] in {':', ' '}:
      inc i
    let start = i
    while i < len(val) and val[i] notin {':', ' '}:
      inc i
    if i > start:
      let tok = val[start ..< i]
      if not tokenIsCuriosityMonitor(tok):
        kept.add(tok)
  return kept.join(":")

proc commandUsesPodman*(cmd: string): bool =
  let podmanExe = resolvedPodmanExePath
  if podmanExe == "":
    return false
  let quoted = quoteShellPosix(podmanExe)
  for token in [quoted, podmanExe]:
    if cmd == token or cmd.startsWith(token & " ") or (" " & token & " ") in cmd:
      return true
  return false

template withPodmanSanitizedEnv*(active: bool, body: untyped) =
  ## Temporarily strip Curiosity env vars (`co-monitor` in `LD_PRELOAD`,
  ## `CURIOSITY_ROOT`, `CURIOSITY_SOCKET_NAME`) around shell-executed Podman
  ## commands, mirroring `build_sanitized_envp` in `run.c`, and restore
  ## Chalk's original environment afterward.
  if not active:
    body
  else:
    let
      hadPreload  = existsEnv("LD_PRELOAD")
      origPreload = getEnv("LD_PRELOAD")
      hadRoot     = existsEnv("CURIOSITY_ROOT")
      origRoot    = getEnv("CURIOSITY_ROOT")
      hadSocket   = existsEnv("CURIOSITY_SOCKET_NAME")
      origSocket  = getEnv("CURIOSITY_SOCKET_NAME")
    try:
      if hadRoot:
        delEnv("CURIOSITY_ROOT")
      if hadSocket:
        delEnv("CURIOSITY_SOCKET_NAME")
      if hadPreload:
        let filtered = filterCuriosityPreload(origPreload)
        if filtered == "":
          delEnv("LD_PRELOAD")
        else:
          putEnv("LD_PRELOAD", filtered)
      body
    finally:
      if hadPreload: putEnv("LD_PRELOAD", origPreload) else: delEnv("LD_PRELOAD")
      if hadRoot: putEnv("CURIOSITY_ROOT", origRoot) else: delEnv("CURIOSITY_ROOT")
      if hadSocket: putEnv("CURIOSITY_SOCKET_NAME", origSocket) else: delEnv("CURIOSITY_SOCKET_NAME")
