# ADR 0008: Restrict the frontend S3 bucket with Origin Access Control instead of Origin Access Identity

**Status:** Accepted
**Date:** 2026-10-10 (recorded retrospectively against the as-built deployment)
**Related:** Diagram 3 (edge and content delivery), ADR 0009 (API Gateway in front of the ALB)

## Context

The frontend is a static site in the S3 bucket `tenanthub-frontend-523516319177`, served through a CloudFront distribution at `tenanthub.ale.name.ng`. The bucket must be readable by CloudFront and by nothing else.

Leaving the bucket public would work and is the path of least resistance, but it defeats the point of putting a CDN in front of it. A publicly readable bucket can be fetched directly at its S3 URL, which bypasses CloudFront entirely: no caching, no HTTPS certificate under the custom domain, no edge locations, and no single place to control access. Visitors would be served from CloudFront while anyone who knows the bucket name could pull objects straight from the origin.

So the bucket needs to be private, with an origin access mechanism that lets exactly one CloudFront distribution read it. AWS offers two.

**Origin Access Identity (OAI)** is the original mechanism, dating from 2012. It creates a special CloudFront principal that is named in the bucket policy. It is still functional and still widely shown in tutorials, but AWS now describes it as legacy and recommends against it for new distributions.

**Origin Access Control (OAC)** replaced it in August 2022. CloudFront signs requests to the origin with SigV4 rather than presenting a special principal identity, and the bucket policy authorises the CloudFront service principal with a condition restricting it to a specific distribution ARN.

The practical differences are not cosmetic:

| | OAI | OAC |
|---|---|---|
| S3 server-side encryption with KMS (SSE-KMS) | Not supported | Supported |
| HTTP methods to the origin | GET and HEAD only | All, including PUT and DELETE |
| S3 regions | Not supported in regions launched after December 2022 | All regions |
| Request signing | Legacy mechanism | SigV4, short-lived |
| AWS guidance | Legacy, not recommended for new work | Recommended |

## Decision

Use **Origin Access Control**. The distribution has an OAC attached to its S3 origin, the bucket blocks all public access, and the bucket policy grants `s3:GetObject` to the `cloudfront.amazonaws.com` service principal with an `AWS:SourceArn` condition naming this distribution's ARN.

The condition is the part that matters. Without it, the policy would authorise the CloudFront service principal generally, which means **any** CloudFront distribution in **any** AWS account could be configured to read the bucket. The `AWS:SourceArn` condition narrows it to one distribution. This is the same class of configuration as the OIDC `sub` claim in ADR 0006: the service principal is the easy half, and the condition is what actually constitutes the boundary.

## Alternatives Considered

### Origin Access Identity

The mechanism most tutorials still demonstrate, and the one a reader would expect to find if they learned this before 2022.

Rejected because AWS classifies it as legacy and it carries real functional limits. The SSE-KMS incompatibility is the one that would bite first: encrypting the bucket with a KMS key is a reasonable future step, and OAI would block it. The region restriction is not relevant to us-east-1 but marks the mechanism as one AWS has stopped extending. Choosing a mechanism its vendor has superseded, for a distribution created in 2026, needs a reason, and there is none.

### Public bucket with S3 static website hosting, no CloudFront

Simpler: enable website hosting, make the bucket public, point DNS at the website endpoint.

Rejected because it gives up HTTPS under the custom domain, which alone settles it. S3 website endpoints do not support HTTPS, so `tenanthub.ale.name.ng` could not be served securely without a CDN in front. It also means no caching, no edge distribution, and an origin that is directly addressable by anyone.

### Public bucket behind CloudFront

Keeps CloudFront for caching, TLS and the custom domain, but leaves the bucket readable so no origin access configuration is needed.

Rejected because it makes CloudFront optional rather than mandatory. Objects remain fetchable at the S3 URL, so none of CloudFront's controls are actually enforced: anything added later at the distribution level, a response headers policy, a WAF, geo restrictions, logging, would apply only to visitors who happened to arrive through the CDN. A control that can be walked around is not a control.

## Consequences

### Positive

- **CloudFront is the only path to the content.** The bucket blocks public access, and the only principal that can read it is one named distribution. Anything configured at the edge is therefore enforced rather than advisory.
- **The future KMS option stays open.** If the bucket is ever encrypted with a customer-managed key, OAC already supports it. OAI would have required migrating the access mechanism first.
- **The mechanism is the current one.** A reader of this architecture in a year's time will find configuration matching current AWS guidance rather than a pattern AWS has deprecated, and the documentation and examples that exist for it will still apply.
- **Access is scoped by resource condition, not by a shared identity.** The bucket policy names a specific distribution ARN, which is auditable from the bucket side alone.

### Negative

- **The bucket policy must name the distribution, so creation order is circular.** The distribution needs the bucket as an origin, and the bucket policy needs the distribution's ARN. The bucket policy can only be written after the distribution exists, which means a first deployment has a window where the origin returns 403. This is a genuine friction point and a common source of confusion on first setup.
- **A missing or wrong `AWS:SourceArn` condition is silently over-permissive.** The distribution serves content identically whether the condition names one distribution or is absent entirely. As with the OIDC trust policy, correct behaviour is not evidence of correct configuration.
- **Most available examples show OAI.** Searching for help produces OAI-era instructions, and following them produces a configuration that works but is the thing this ADR rejected. The surrounding material has not caught up with the recommendation.
- **The frontend has no automated deployment.** This ADR covers how CloudFront reaches the bucket, not how content gets into it. Objects are uploaded manually and CloudFront invalidation is a manual step, so a frontend change requires remembering both. The API has a pipeline (ADR 0005) and the frontend does not, which is an asymmetry in the deployment story rather than in this decision.
- **There is no `s3:ListBucket` grant, so a missing object returns 403 rather than 404.** Harmless, and arguably preferable, but it means a mistyped path produces an access-denied response and the first instinct is to suspect the OAC configuration rather than a typo.
