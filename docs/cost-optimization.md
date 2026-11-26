# Cost Optimization

What this architecture costs, and which design decisions were made because of it.

Cost is the single most influential constraint on this deployment. The account runs under a **$25/month budget** with alerts at 50, 80 and 100 percent. Several choices that look unconventional are conventional choices that did not fit that ceiling, and the [ADRs](adr/README.md) say so individually. This document gathers the arithmetic in one place.

All figures are `us-east-1` list prices. Actual spend during the build was lower, because free tier credits absorbed much of it, but the structural numbers are what the decisions were made against.

---

## What bills by the hour, and what does not

This is the distinction the whole cost strategy rests on.

**Hourly, regardless of traffic:**

| Resource | Rate | Monthly if left running |
|---|---|---|
| Application Load Balancer | $0.0225/hour plus LCU | ~$16.43 base |
| Fargate, 2 tasks at 0.25 vCPU / 0.5 GB | ~$0.0123 per task-hour | ~$18 |
| Public IPv4, one per task | $0.005/hour each | ~$7 |
| Route 53 hosted zone | $0.50/month flat | $0.50 |
| Secrets Manager, one secret | $0.40/month flat | $0.40 |
| **Total** | | **~$42** |

**Per request or per GB, falling to near zero when idle:**

DynamoDB on-demand, API Gateway, SQS, SNS, EventBridge, CloudFront, S3 storage, ECR storage, CloudWatch Logs ingestion.

The hourly tier alone exceeds the budget by 68 percent. Everything below follows from that.

---

## The teardown pattern

The ALB and the Fargate tasks are destroyed between working sessions and recreated at the start of the next one. See [ADR 0011](adr/0011-teardown-spinup-for-cost-control.md).

| | Monthly |
|---|---|
| Hourly tier left running continuously | ~$41 |
| Hourly tier at roughly 30 hours of actual use | **under $5** |

That is the largest single cost lever in the project, and it is the reason the environment fits the budget at all.

What stays provisioned is everything that costs nothing at rest: the VPC and its subnets, security groups, DynamoDB tables and their data, ECR images, the S3 bucket, the CloudFront distribution, the API Gateway REST API, the messaging resources, and all IAM roles. Tearing those down would cost working time and save nothing.

Two standing charges are accepted deliberately. The **Route 53 hosted zone at $0.50/month** is kept because deleting it destroys every record and recreating it means new name servers and a registrar update. The **Secrets Manager secret at $0.40/month** is kept because the alternative stores the Paystack key somewhere less appropriate for a credential.

---

## Decisions driven by cost

### No NAT Gateway

A NAT Gateway costs **$0.045/hour, about $32.85/month**, plus $0.045 per GB processed. One gateway exceeds the entire project budget. The production-correct arrangement, one per Availability Zone so an AZ failure does not sever egress, is roughly **$65/month**.

Instead, the Fargate tasks run in the public subnets with public IP addresses and reach the internet through the Internet Gateway, which costs nothing. See [ADR 0002](adr/0002-public-subnets-no-nat-gateway.md).

The alternative that looked promising and failed on arithmetic: VPC interface endpoints for `ecr.api`, `ecr.dkr` and `logs` at roughly $0.01/hour per endpoint per AZ, which across two AZs is about **$43/month**, more than the single NAT Gateway they would replace. They also cannot reach Paystack, which is a third-party API on the public internet, so a NAT Gateway would still be required. The endpoint spend would have been additive rather than substitutive.

**Cost of this decision: $0. Cost avoided: $32.85 to $65/month.**

### DynamoDB on-demand rather than provisioned or RDS

A `db.t3.micro` RDS instance bills continuously and cannot be scaled to zero between sessions, which would have made it the largest standing line item in the budget. It would also have pulled the networking decision with it, since reaching a private-subnet database for migrations or inspection needs either a bastion host or a NAT path.

DynamoDB on-demand bills per request and falls to zero when idle, which matches both the traffic shape and the teardown pattern. Provisioned capacity was also rejected: it carries a standing free tier allowance of 25 read and 25 write units, which would have made the tables nominally free, but it requires a traffic baseline to size against and this workload has none. See [ADR 0003](adr/0003-dynamodb-over-rds.md).

**Cost at rest: $0.**

### DynamoDB Gateway Endpoint

Gateway endpoints exist only for S3 and DynamoDB, and they carry **no hourly charge and no per-GB charge**. The interface endpoint alternative would have billed roughly $0.01/hour per AZ plus data processing for the same capability. See [ADR 0004](adr/0004-dynamodb-gateway-endpoint.md).

Beyond being free, it removes DynamoDB from the list of things that would justify a NAT Gateway in a future private-subnet deployment, so database traffic is already handled when that migration happens.

**Cost: $0, at any traffic volume.**

### Minimum viable Fargate task sizing

256 CPU units and 512 MB is the smallest viable Fargate configuration. The service is light, so this was chosen as a floor rather than derived from load testing. At roughly $0.0123 per task-hour, two tasks cost about $18/month continuously, which is most of the budget on its own and the direct reason for the teardown pattern.

### GitHub Actions rather than CodePipeline

Worth stating plainly because the instinct is to claim a saving here and the claim would be wrong. **CodePipeline includes one free active V1 pipeline per month**, and CodeBuild's free tier covers a workload this size, so the AWS-native path would have been close to free. GitHub Actions was chosen on source topology and simplicity, not cost. See [ADR 0005](adr/0005-github-actions-over-codepipeline.md).

Actions minutes are free because the repository is public. On a private repository this would bill against a monthly allowance.

### REST API rather than HTTP API

HTTP APIs bill $1.00 per million requests against $3.50 for REST. At this volume both sit inside the free tier, so the saving is theoretical and the REST API's request validation and usage plan features decided it instead. See [ADR 0009](adr/0009-api-gateway-in-front-of-alb.md).

---

## What the alternatives would have cost

The architecture that most reviewers would expect, priced out:

| Component | Conventional choice | Monthly | What was done instead | Monthly |
|---|---|---|---|---|
| Egress from private subnets | NAT Gateway per AZ | ~$65 | Public subnets, IGW | $0 |
| Data store | RDS `db.t3.micro` | ~$15 plus storage | DynamoDB on-demand | ~$0 at rest |
| AWS service access | Interface endpoints | ~$43 | Gateway endpoint | $0 |
| API enforcement | NLB plus VPC Link | ~$16 | Public ALB | $0 extra |
| Compute availability | Always running | ~$41 | Teardown between sessions | under $5 |
| **Total** | | **~$180** | | **under $6** |

The gap between those columns is the entire cost case for this architecture, and `production-readiness.md` records exactly which of those conventional choices would be required if the system carried real tenants.

---

## Free tier

The account is on the credits-based free tier model that applies to accounts created after 15 July 2025, where a new account receives up to $200 in credits rather than the legacy allowance of 750 instance hours per month for twelve months. Credits absorbed most of the actual spend during the build.

Two consequences worth knowing:

- **Fargate has no free tier at all.** EC2 had an instance-hour allowance under the legacy model; Fargate never has one under either. On a free tier account the practical gap between the EC2 and Fargate options is wider than list prices suggest, which is noted in [ADR 0001](adr/0001-ecs-fargate-over-ec2.md).
- **NAT Gateways have no free tier.** The $32.85/month is unavoidable from the first hour.

Free tier status is visible at Billing and Cost Management → Free tier.

---

## Monitoring spend

### Budget alerts

An AWS Budget is configured at $25/month with alerts at 50, 80 and 100 percent, delivered by email. This is the only automated cost signal in the account and it is reactive: it reports after spend has occurred, it does not prevent it.

### Investigating a spike

Billing and Cost Management → **Cost Explorer**, group by Service, daily granularity. The likely causes in order:

1. An ALB left running after a session, at $0.54/day.
2. Fargate tasks left at desired count 2, at roughly $0.59/day.
3. Public IPv4 charges, which follow the tasks.
4. An orphaned load balancer left behind by a failed teardown, billing silently with no target group attached.

The incident procedure is in [`runbook.md`](runbook.md).

---

## Further reductions available

Not implemented, listed for completeness:

- **Graviton (ARM64) Fargate tasks** bill about 20 percent less, at $0.03238 per vCPU-hour against $0.04048. The image would need building for ARM64.
- **Fargate Spot** is roughly 70 percent cheaper and suits a non-production environment well, with the trade that tasks can be interrupted on two minutes' notice.
- **An S3 Gateway Endpoint**, which is free, would keep ECR layer traffic off any future NAT path. Worth adding regardless, and currently missing.
- **An ECR lifecycle policy** to expire untagged images. Storage is pennies at four images, and it grows unbounded without one.
- **A CloudWatch Logs retention policy.** The log group currently retains indefinitely, so ingestion cost accumulates slowly and permanently.
