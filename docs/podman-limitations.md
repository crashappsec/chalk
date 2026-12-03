# Podman preparation limits

Podman instrumentation wraps selected local Linux builds. Unsupported invocations
run through the native engine. A successful native fallback can therefore
produce an image without a Chalk mark. Check the mark and application behavior
when assessing an instrumented build.

The implementation requires a local engine and compatible binary, command,
host, and image platforms. It refuses unresolved image identities and conflicting
platform declarations. Remote services cannot use the local workspace paths
that instrumentation supplies. The implementation does not detect an existing
image whose contents contradict its own platform metadata.

The command-line classifier supports an explicit set of build options. Other
options, unsupported Containerfile forms, unavailable startup configuration,
reserved image paths, and unsupported context arrangements can prevent
instrumentation. Chalk can run the original command if preparation fails.
If an instrumented build exits normally with a nonzero status, Chalk prints
the status to stderr, retries once with the original arguments, and returns
the native exit status. Both attempts write to the caller's stdout and stderr.
A build can run twice and repeat any side effects of its steps.

Cancellation, signal termination, timeouts, indeterminate launch or wait
outcomes, and post-build collection failures do not trigger a retry.

The reserved-path check runs before Chalk copies its files into the image.
A customer file at a reserved path can cause the instrumented attempt to fail.
The native retry uses the original recipe, so it can succeed and preserve
the customer file and startup configuration.

The oldest supported Podman and Buildah versions have not been established.
Version-specific successful comparisons establish observations for those
fixtures and commands. They do not establish a general version floor or full
support for those engine releases. A per-instruction network optimization uses
a conservative Buildah threshold independently of the general host gate.

Podman build and push commands (`podman build` and `podman push`) evaluate and
enforce configured build policies using the same policy engine and rules as
Docker, with the following contract and remaining limitations:

- **Stage reachability (`--skip-unused-stages`):** By default, Podman build
  policy evaluation checks reachable stages only (matching BuildKit and Buildah's
  default `--skip-unused-stages=true`), unless `--skip-unused-stages=false` is
  explicitly passed.
- **Uninstrumentable builds:** Builds that Chalk cannot wrap or instrument
  (`FROM scratch`, `podman.wrap_entrypoint = false`, cross-platform builds,
  `virtual_chalk`) still undergo build policy evaluation and enforcement before
  Chalk decides whether to instrument or pass through. Enforcing violations exit
  `1` without launching `podman`; passing and observe-mode builds flush policy
  reports and `GITHUB_STEP_SUMMARY` before handing off to native `podman build`.
- **Unrecognized build or push forms:** When an enforcing policy is active and a
  `podman build` or `podman push` invocation cannot be parsed (for example,
  unrecognized flags or `-f -`), Chalk evaluates the failure under
  `policy.on_error` rather than silently bypassing enforcement.
- **Out-of-scope commands (follow-up):** `podman manifest push` and direct
  `buildah bud` invocations are not yet policy-gated.
- **Redbox / DNS policies:** Policy-controlled Redbox DNS modes (`enable` /
  `disable` / `auto`) are deferred to a follow-up phase.

Registry transfer, backend report receipt and association, execution telemetry,
and heartbeat validation require separate end-to-end evidence. Installer behavior
and stale interposition copies remain outside this preparation.
