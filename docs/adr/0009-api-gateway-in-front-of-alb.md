# ADR 0009: Put API Gateway in front of the ALB as the public API entry point

**Status:** Accepted
**Date:** 2026-10-13 (recorded retrospectively against the as-built deployment)
**Related:** Diagram 3 (edge and content delivery), ADR 0001 (Fargate over EC2), ADR 0011 (teardown and spinup for cost control), `production-readiness.md`

## Context

The API runs on Fargate tasks behind an internet-facing Application Load Balancer. An ALB is a good load balancer and nothing more: it distributes requests across healthy targets, performs health checks, and terminates connections. It has no concept of an API.

The capabilities a public API surface normally needs are absent at the ALB layer:

- **Request validation** against a schema, so malformed requests are rejected before reaching the application.
- **Throttling**, both account-wide and per client, so one caller cannot exhaust the service.
- **API keys and usage plans**, so access can be issued, measured and revoked per consumer.
- **Authorizers**, so authentication is enforced at the edge rather than in every handler.
- **Stages**, so a deployment of the API surface is a versioned, promotable thing.

Implementing those in the Express application is possible but puts cross-cutting concerns into application code, where each one has to be written, tested and kept consistent. A managed API front door provides them as configuration.

The frontend is served from CloudFront over HTTPS at `tenanthub.ale.name.ng`. The API therefore has to be reachable over HTTPS too, or browser requests from the frontend fail as mixed content.

## Decision

Place **API Gateway in front of the ALB** as the public entry point for the API.

- A **REST API** with a `{proxy+}` catch-all resource and `ANY` method, so every path and verb is forwarded without enumerating routes.
- An **`HTTP_PROXY` integration** targeting the ALB's DNS name, passing the request through unchanged.
- A **`prod` stage**, which is what the custom domain maps to.
- **`api.ale.name.ng` resolves to API Gateway**, which is the address the frontend calls.

The request path is: client → `api.ale.name.ng` → API Gateway (`prod` stage) → ALB → target group → Fargate task.

REST API rather than HTTP API because the features that justify a gateway at all, request validation, usage plans and API keys, are REST API capabilities. At this request volume both variants are inside the free tier, so the price difference between them is theoretical.

The integration URI embeds the ALB's DNS name, which changes every time the ALB is recreated under the teardown and spinup pattern in ADR 0011. `update-apigw-integration.sh` repoints the integration and redeploys the `prod` stage, and it runs as a required step in the session startup sequence.

## Alternatives Considered

### ALB only, no API Gateway

Point `api.ale.name.ng` straight at the ALB and let the application handle everything the gateway would.

Rejected because it gives up the entire managed front door. Throttling, request validation, API keys and usage plans would each become application code, and the API would have no stage concept. It would also mean the public API address is tied directly to the ALB, so the DNS churn from the teardown cycle would be visible to every client rather than absorbed behind a stable custom domain.

### API Gateway with VPC Link to an internal ALB

The fully locked-down version: the ALB becomes internal rather than internet-facing, so API Gateway is the only route to the tasks and the gateway's controls cannot be bypassed.

Rejected on cost. VPC Link for a REST API targets a Network Load Balancer, so this requires an NLB in front of the internal ALB, at roughly $16/month plus capacity units, against a $25/month total budget. It also adds a component whose only purpose is satisfying the integration mechanism. This is the correct production design and is recorded in `production-readiness.md`.

### HTTP API instead of REST API

Cheaper at $1.00 per million requests against $3.50, and lower latency.

Rejected because request validation, usage plans and API keys are REST API features. Choosing the cheaper variant would mean provisioning a front door without the controls that are the reason to want one.

## Consequences

### Positive

- **The managed front door is available as configuration.** Throttling, request validation, API keys, usage plans and authorizers can be added at the gateway without touching application code, and apply to every route through the `{proxy+}` resource.
- **Clients get HTTPS regardless of what the ALB does.** API Gateway terminates TLS with an ACM certificate, so `api.ale.name.ng` is served over HTTPS and browser requests from the CloudFront-hosted frontend are not mixed content. This matters more than it looks, because the ALB itself has only an HTTP:80 listener.
- **The public API address is stable across teardown cycles.** The ALB's DNS name changes on every spinup, but clients never see it. They address the custom domain, and the churn is absorbed inside the integration configuration. Without the gateway, every rebuild would change the API's public address.
- **Stages make the API surface versionable.** `prod` is a deployed snapshot of the API configuration, and a second stage can be added without affecting it.
- **Cost is effectively zero.** API Gateway bills per request with no hourly charge, and this volume sits inside the free tier.

### Negative

- **The gateway-to-ALB hop is unencrypted.** API Gateway is not in the VPC, so it reaches the ALB over the public internet by its DNS name, and the ALB has been confirmed to carry an **HTTP:80 listener only**. An ACM wildcard certificate for `*.ale.name.ng` is issued and available but is attached to CloudFront, not to any ALB listener. The client-facing leg is encrypted; this backend leg is not, and it carries the same payloads including payment-related requests. Adding an HTTPS:443 listener with the existing certificate and pointing the integration at it is the fix, and it is recorded in `production-readiness.md`.
- **The ALB is still internet-facing, so the gateway's controls are not a hard boundary.** Anyone who discovers the ALB's DNS name can address it directly and bypass throttling, API keys and request validation. The controls govern the documented path, not every possible path. The complete fix is the VPC Link design rejected above; a cheaper partial measure is requiring a shared secret header that only API Gateway sends and the application checks.
- **The integration breaks on every spinup until it is repointed.** The integration URI embeds the ALB DNS name, so after a rebuild the gateway proxies to a host that no longer exists. Because the gateway is the public entry point, this takes the API down for clients entirely until `update-apigw-integration.sh` runs and the stage is redeployed. The dependency is handled by the startup sequence, but it is a single forgotten step between a working API and a broken one.
- **An extra hop, with its own latency and failure mode.** Every request now traverses API Gateway before reaching the ALB.
- **REST API integrations time out at 29 seconds.** Not a constraint for this workload, but it is a ceiling the ALB alone would not impose.
- **The configured capabilities are mostly unused.** Request validation, API keys, usage plans and authorizers are available and none are currently configured. The gateway is doing proxying and TLS termination; the features that justified choosing it over an ALB-only design are provisioned capacity rather than demonstrated function. Configuring at least throttling would close the gap between the rationale and the deployment.
- **No WAF.** API Gateway supports AWS WAF and none is attached, so there is no managed rule protection at the edge.

## Verification performed

The ALB listener configuration was checked in the EC2 console: **HTTP:80 only, no HTTPS:443 listener.** The ACM wildcard certificate for `*.ale.name.ng` and `ale.name.ng` is issued in us-east-1 and in use by CloudFront, not by the ALB.

## Sources

- API Gateway REST and HTTP API pricing and free tier: [API gateway pricing comparison 2026](https://zuplo.com/learning-center/api-gateway-pricing-comparison-2026)
