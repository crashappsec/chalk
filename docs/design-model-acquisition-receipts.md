# Signed model acquisition receipts

## Status and boundary

`producer/modelacquisition` is Chalk's strict, versioned producer profile for
signed model/AI-component acquisition receipts. It implements local streamed
hashing, detached Ed25519 signatures, explicit acquisition gaps, pinned key
metadata, deterministic retry identity, and a bounded metadata-only handoff for
Hydraulics and `crashappsec/api#441`.

This is a producer reference implementation with real fixtures. It does **not**
claim that a producer, Hydraulics flow, ClickHouse relation, or cross-tenant API
verification deployment is active.

The profile deliberately separates these claims:

| Observation                      | What it establishes                                                                               | What it does not establish                                                                |
| -------------------------------- | ------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------- |
| Streamed SHA-256 and byte count  | The digest/size of bytes read from one opened local artifact                                      | Source, license, training provenance, safety, quality, or provider data use               |
| Valid detached signature         | The pinned publisher key signed the exact canonical payload                                       | That the asserted source revision was independently resolved                              |
| `coverage.state=complete`        | Every member of the **signed declared set** was read and met any declared digest/size expectation | That no other files exist upstream or that an external model release is globally complete |
| Matching observed weights digest | The independently supplied weights digest agrees with the signed weights artifact                 | Any broader model assurance claim                                                         |
| `not_revoked` trust snapshot     | The provisioned snapshot carried that state and a revocation receipt reference                    | Current external revocation/deletion when verifying offline                               |

License, training provenance, safety/quality, and provider data use remain
`unknown`. Source revision remains `publisher_assertion_only`, and current
revocation remains `unknown_offline` in the signed limitations and verification
result.

## Acquisition profile

Receipt schema: `crashoverride.chalk.model-acquisition-receipt.v1`.

The signed payload binds:

- origin and destination tenant, publisher subject, model name/version/URI, and
  format;
- publisher source repository and immutable 40- or 64-character revision
  assertion;
- exactly one declared weights artifact and up to 63 config, tokenizer,
  processor, or generic component artifacts;
- each observed artifact's normalized relative name, role, format, SHA-256,
  size, and `streamed` acquisition marker;
- per-role and aggregate expected/observed/verified counts, closed-reason gaps,
  and `outside_declared_set=unknown`;
- issue/expiry times and the fixed limitations above.

A declared artifact can end in `open_failed`, `read_failed`, `digest_mismatch`,
`size_mismatch`, or `digest_and_size_mismatch`. A mismatch is not silently
dropped: the observed digest remains signed and the gap makes coverage
incomplete. An incomplete receipt can be valuable signed evidence, but it is not
accepted as complete acquisition and cannot produce an API registration.

Producer filesystem paths exist only in local `ArtifactSpec.Path` input. They
are never copied into the signed payload, receipt, API request, or Hydraulics
handoff. Model/config/tokenizer bytes are never receipt fields.

### Caller information is not authority

`Envelope.Caller` is an optional, explicitly unsigned compatibility slot for a
caller-provided model/source hint in a **standalone receipt**. It is bounded,
informational, ignored by verification, and stripped by `BuildHandoff`; the
handoff schema and validator reject any non-nil caller field. It is also omitted
from API requests. Changing caller hints therefore cannot change handoff bytes
or retry identity, and does not change the standalone receipt signature or ID.
Caller repository hints reject userinfo, queries, fragments, `file:` URIs, and
local paths, preventing credential-bearing URLs from entering even standalone
receipts.

Only the independently provisioned producer/publisher key's signature
authorizes the signed `Payload.Source` assertion; that assertion still is not
independent source resolution.

This is intentionally stricter than treating the existing caller-attestation
plugin's free-form `info.source` or `info.revision` as provenance.

## Streaming and resource bounds

`Hash` reads through a fixed reusable buffer. The default is 128 KiB, with an
allowed range of 4 KiB through 1 MiB. It does not allocate from artifact size,
load a model into memory, or mmap model content. `Acquire` opens and hashes one
artifact at a time. Within one acquisition, a successful file is hashed once
per cleaned absolute, symlink-resolved canonical path. Aliases must have
identical digest/size expectations. Every cached alias is re-stat'ed, and a
changed file identity, size, or modification time aborts acquisition rather
than reusing stale evidence. Failed opens/reads are not cached.

Cancellation, read errors, no-progress readers, integer overflow, and buffer
limits are explicit.

Other bounds are:

| Item                                       | Bound            |
| ------------------------------------------ | ---------------- |
| Declared artifacts / API component digests | 64               |
| Signed receipt validity                    | At most 24 hours |
| Wire receipt                               | 96 KiB           |
| Hydraulics handoff                         | 128 KiB          |
| API registration request                   | 64 KiB           |
| Trust anchors                              | 64               |

Tests include a real small SafeTensors file, valid config/tokenizer/processor /
extra-component JSON, a generated valid 8 MiB SafeTensors artifact, and a 16 MiB
pattern stream that records the maximum read-buffer request. Large artifacts
are generated at test time rather than committed as bulky binaries.

## Detached signature and trust

The detached signature uses Ed25519 over compact JSON:

```text
{
  "domain": "crashoverride.chalk.model-acquisition.v1",
  "origin_tenant": "...",
  "destination_tenant": "...",
  "payload": <canonical Payload JSON>
}
```

Signed structs have fixed field order, artifacts and gaps are name-sorted, role
coverage uses the fixed role order, timestamps are canonical UTC, and signed
payloads contain no maps. The parser rejects unknown fields, duplicate JSON
keys, trailing values, non-UTF-8 input, non-canonical base64, inconsistent
coverage, invalid identities, and unsupported schema/domain versions.

The key ID matches api#441's MODEL-purpose `FederationKeyID`:

```text
fek_ + first_28_hex(sha256(hex_lowercase(ed25519_public_key) + "|FEDERATION_KEY_PURPOSE_MODEL"))
```

Public keys are **not** trusted from a receipt. A separately provisioned
`crashoverride.chalk.model-acquisition-trust.v1` store binds key ID, public key,
origin tenant, destination tenant, publisher, not-before/expiry, and a
revocation snapshot with an observation time and receipt reference. Revoked,
expired, wrong-origin, wrong-destination, wrong-publisher, unknown-revocation,
missing, and future keys are not accepted. Offline verification requires an
explicit verification time and cannot learn current revocation or deletion.

## Hydraulics and api#441 handoff

Hydraulics schema: `crashoverride.chalk.model-acquisition-handoff.v1`. The
strict draft-07 schema is
`producer/modelacquisition/schemas/crashoverride.chalk.model-acquisition-handoff.v1.schema.json`.
Every object is closed and all collections/strings are bounded; there are no
raw-content, private-key, credential, or local-path properties.

A handoff contains the signed receipt, provisioned signer expiry/revocation
snapshot, stable `source_id`, and one of:

- `api_state=eligible` with an api#441 `RegisterModelStatementRequest`; or
- `api_state=withheld_incomplete` with no API request.

`BuildHandoff` first verifies signature, trust, and freshness. Incomplete
acquisition is handed off only as incomplete evidence. The API statement is
signed separately using `crashoverride.federation.model.v1` and the exact
api#441 `ModelStatement` protojson shape. Its weights digest is
`artifactSha256`; all sorted artifact digests are `componentDigests`; the
mutation idempotency key is the deterministic receipt ID.

The API projection does not enlarge api#441 semantics. Its verifier still
reports source revision/component coverage and the unsupported assurance
dimensions according to its own contract. Digest agreement is not source truth.
The richer receipt must remain available to a strict consumer through the
reviewed Hydraulics relation; the generic model-statement API cannot currently
represent every strict field.

`HandoffPublisher` accepts only an already bounded metadata JSON body.
`BuildHandoff` and `ParseHandoff` validate and canonically encode once, retaining
a private deep snapshot. CLI marshaling and `PublishHandoff` retries reuse those
bytes without repeating JSON validation/encoding. Any subsequent mutation falls
back to full validation and re-encoding, preventing stale cached output.

`PublishHandoff` makes one attempt and performs no automatic retry. After an
uncertain outcome, retry the same `Handoff`: receipt bytes, handoff bytes,
source ID, and API idempotency key remain identical. Transport sequence or
ingestion time is not a producer watermark, signature, completeness claim, or
trust decision.

## CLI and fixtures

From `producer/modelacquisition`:

```bash
go run ./cmd/chalk-model-acquisition produce \
  -spec testdata/spec.json \
  -key /secure/path/base64-ed25519-private.key \
  -trust testdata/trust.json \
  -receipt /tmp/receipt.json \
  -handoff /tmp/handoff.json \
  -at 2026-02-03T04:06:06Z

go run ./cmd/chalk-model-acquisition verify \
  -receipt testdata/valid.receipt.json \
  -trust testdata/trust.json \
  -at 2026-02-03T04:06:06Z \
  -observed-sha256 19e599bcd433d88336df2d2f0abc4c871c2275105783981e76d88138e44816bb \
  -source-repository https://models.example.test/crashoverride/fixture-transformer \
  -source-revision aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa

go run ./cmd/chalk-model-acquisition api \
  -handoff testdata/handoff.json \
  -trust testdata/trust.json \
  -at 2026-02-03T04:06:06Z
```

The key file is canonical base64 of a 64-byte Ed25519 private key. The committed
trust/receipt fixtures are synthetic and non-production. Their deterministic
test-only private key exists only as a fixed test constant; it must never be
deployed.

`testdata` contains the reproducible spec, valid signed receipt, trust snapshot,
handoff, API request, and real model components. Behavior tests create wrong
hash/source/signature, expiry, revoked/wrong-subject/wrong-destination key,
incomplete acquisition, API tamper, strict-parser, maximum-shape, and
deterministic retry cases. Additional regressions cover the real API enum key
identity, caller credential/path rejection and handoff stripping, 64 canonical
file aliases with one hash, cached size/mtime mutation failures, and exact JSON
encoding counters.

## Verification

From the repository root:

```bash
make model-acquisition-check
make model-acquisition-api-compat CHALK_API_DIR=/path/to/crashappsec/api
```

The first target runs `gofmt` validation, `go vet`, `go test ./...`, and
`go test -race ./...` inside the nested Go module. The second uses a temporary
Go workspace (without modifying the API checkout) to call the real api#441
`FederationKeyID` and `ModelSigningBytes`, resolve the committed key through the
trust/receipt/API statement, and verify both signature paths. Setting
`CHALK_API_DIR` on `model-acquisition-check` also runs this compatibility test.

Run the validated-byte reuse benchmarks with:

```bash
cd producer/modelacquisition
go test -run '^$' -bench HandoffMarshal -benchmem
```

## Producer deployment gates

All of the following remain external activation gates:

1. **Key and identity enrollment.** Provision distinct production Ed25519 keys
   through approved key management, pin each destination/origin/publisher/MODEL
   purpose relationship in api#441, and validate expiry, rotation, revocation,
   and recovery. Do not use fixture keys.
2. **Current revocation.** Supply an authenticated online federation
   revocation/deletion check at verification time. Offline results retain
   `current_revocation=unknown` and are not a substitute for this check.
3. **Hydraulics production binding.** Replace test-only transport examples with
   this reviewed schema, dedicated bounded flow/binding, scoped credentials,
   finite producer/tenant allowlists, and exact NATS subjects. Enforce the 128
   KiB profile limit alongside deployment limits and initialize the required
   scoped publish-error metrics, including zero values.
4. **Owned durable projection.** Implement and migrate the reviewed
   `clickhouse_rt` table/relation and API-owned consumer. Deduplicate exact
   `(tenant, producer, schema, source_id, digest)` retries, retain conflicts,
   preserve incomplete/unknown coverage, and do not infer a relation from these
   producer fixtures.
5. **Authenticated service path.** Verify producer JWT/NATS identity and tenant
   at ingress. API service hops must use the shared `authnz-go/hop` path with the
   caller service credential and unchanged transaction token; request-body
   identity is not authorization.
6. **Real interoperability.** Run deployed, non-synthetic multi-component and
   large-model producers against api#441 and Hydraulics. Exercise valid,
   duplicate, conflict, wrong tenant/key/source/hash/signature, revoked,
   expired, incomplete, quarantine, redrive, and restart cases. Validate the
   actual protobuf registration and read-back receipt.
7. **Operations and rollback.** Set numeric latency/freshness/capacity SLOs;
   test watermarks, backfill, uncertain retry, full-binding behavior,
   quarantine/redrive, monitoring, rollback, and deletion handling for each
   producer/tenant. Quiesce publishers and drain relevant consumers before a
   destructive layout rollback.
8. **Independent semantic/security review.** Review canonicalization, key
   governance, source assertion authority, schema compatibility, tenant
   isolation, and the API/Hydraulics consumer. A fixture suite is not production
   fill-rate, source-truth, legal, training, safety, or provider-behavior
   certification.
