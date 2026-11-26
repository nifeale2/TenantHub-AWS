# Architecture Decision Records

This directory records the architectural decisions taken while building and deploying TenantHub on AWS.

Each ADR covers one decision: the forces that constrained it, what was chosen, what was rejected and why, and the consequences, including the ones that are inconvenient. They are written against the deployment as built, not as an idealised design. Where the running architecture diverges from what a production system would do, the ADR says so and points at `production-readiness.md` rather than hedging.

ADRs are numbered in the order the decisions were taken. Numbers are never reused and never reassigned. An ADR is not edited once accepted; if a decision is revisited, a new ADR supersedes it and both remain.

## Format

Every record follows the same four sections:

- **Context** — the forces in play: constraints, costs, existing commitments, and what was already running.
- **Decision** — what was chosen, stated specifically enough to verify against the account.
- **Alternatives Considered** — what else was on the table and the reason it lost.
- **Consequences** — what follows, positive and negative. The negative list is not decoration; several of these decisions carry real limitations and the records name them.

## Index

| # | Decision | Status | Diagram |
|---|---|---|---|
| [0001](0001-ecs-fargate-over-ec2.md) | Run the API on ECS Fargate instead of EC2 with Auto Scaling | Accepted | 1 |
| [0002](0002-public-subnets-no-nat-gateway.md) | Place Fargate tasks in public subnets and run no NAT Gateway | Accepted | 1, 2 |
| [0003](0003-dynamodb-over-rds.md) | Use DynamoDB as the data store instead of a relational database | Accepted | 1 |
| [0004](0004-dynamodb-gateway-endpoint.md) | Reach DynamoDB through a VPC Gateway Endpoint | Accepted | 1, 2 |
| [0005](0005-github-actions-over-codepipeline.md) | Use GitHub Actions for CI/CD instead of CodePipeline and CodeBuild | Accepted | 4 |
| [0006](0006-oidc-over-static-access-keys.md) | Authenticate GitHub Actions to AWS with OIDC instead of static access keys | Accepted | 4 |
| [0007](0007-secrets-manager-vs-ssm-parameter-store.md) | Keep secret material in Secrets Manager and pass non-secret config as plain environment variables | Accepted | 1 |
| [0008](0008-cloudfront-oac-over-oai.md) | Restrict the frontend S3 bucket with Origin Access Control instead of Origin Access Identity | Accepted | 3 |
| [0009](0009-api-gateway-in-front-of-alb.md) | Put API Gateway in front of the ALB as the public API entry point | Accepted | 3 |
| [0010](0010-sqs-with-dlq-for-payment-events.md) | Build the payment event path on EventBridge, SNS and SQS with a dead-letter queue | Accepted | 5 |
| [0011](0011-teardown-spinup-for-cost-control.md) | Tear down and recreate hourly-billed resources between working sessions | Accepted | All |

## Themes

Three constraints run through most of these records and are worth reading as a set.

**Cost.** A $25/month ceiling is the single most influential force in the architecture. It is the reason there is no NAT Gateway (0002), the reason the data store bills per request rather than per hour (0003), and the reason the serving tier is destroyed between sessions (0011). Several decisions that look unconventional are conventional decisions that did not fit the budget, and the records say which.

**Conditions, not principals.** Three separate places in this architecture grant access to an AWS service principal or an external identity provider, where the actual security boundary is a condition attached to the grant rather than the grant itself: the OIDC trust policy's `sub` claim (0006), the CloudFront bucket policy's `AWS:SourceArn` (0008), and the DynamoDB endpoint policy (0004, where the condition is absent). In each case the deployment behaves identically whether the condition is tight or missing. These are the configurations where correct behaviour is not evidence of correct configuration.

**Built ahead of need.** Several pieces are in place and verified without yet carrying production work: the empty private subnets that the tasks migrate into (0002), the SSM parameter hierarchy that a second environment would read from (0007), API Gateway's validation, throttling and usage plans, available and unconfigured (0009), and the event path, whose routing is tested end to end while its first consumer is still to be written (0010). These are deliberate. The decisions that are expensive to change later are the ones made when the plumbing is laid, not when the first caller arrives, and building the structure early is what makes the expansion a configuration change rather than a redesign. Each record states which parts are exercised and which are waiting, and the diagrams show the difference rather than drawing everything as live.

## Known gaps

Collected from the Consequences sections, the items a reader should not have to hunt for:

- **The ALB has an HTTP:80 listener only.** Clients reach the API over HTTPS because API Gateway terminates TLS, but the API Gateway to ALB hop crosses the public internet unencrypted. An issued ACM wildcard certificate exists and is not attached to the ALB (0009).
- **Tenant isolation is an application property, not an enforced one.** The tasks table is partitioned by `projectId` rather than `tenantId`, and the task role grants whole-table access rather than using leading-key access control (0003).
- **The ALB is internet-facing, so API Gateway's controls can be bypassed** by addressing the ALB directly. The VPC Link design that closes this was rejected on cost (0009).
- **No automatic rollback on deploy.** `UpdateService` performs a rolling deploy; a task that passes its health check but behaves incorrectly stays deployed (0005).
- **The dead-letter queue is configured but not yet exercised,** because the event path is built ahead of its first consumer by design (0010).
- **No CloudWatch alarms anywhere,** including on the DLQ depth (0010) and the budget (0011).
- **The frontend has no deployment pipeline.** Objects are uploaded and CloudFront invalidated by hand (0008).
- **The environment is defined by imperative scripts, not infrastructure as code** (0011).

The target design these point toward is documented in `production-readiness.md`.
