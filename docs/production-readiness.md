# Production Readiness

This document describes what would change if TenantHub carried real tenants and real money, and why those changes were not made in the deployment described in [`architecture.md`](architecture.md).

It exists because several decisions in this build were shaped by a hard $25/month budget and by the project being a single-operator learning build with no users. Those are legitimate constraints and the [ADRs](adr/README.md) record them honestly, but a reader is entitled to know whether the gaps are understood or merely unnoticed. Everything here is the former.

Items are grouped by what drives them, and each states the current position, the target, and the cost of getting there. The costs are the reason most of these are gaps rather than oversights: the items in the first two sections together exceed the project's entire budget several times over.

---

## 1. Security and data protection

### 1.1 Terminate TLS at the load balancer

**Highest priority item in this document.**

**Now.** The ALB carries an HTTP:80 listener only. Clients reach the API over HTTPS because API Gateway terminates TLS, but the API Gateway to ALB hop crosses the public internet unencrypted, carrying the same request bodies including payment-related data.

**Target.** An HTTPS:443 listener on the ALB using the existing ACM wildcard certificate for `*.ale.name.ng`, with the API Gateway integration URI pointing at it, and the HTTP:80 listener either removed or redirecting to 443.

**Cost.** None. The certificate is already issued in `us-east-1` and in use by CloudFront; ACM certificates attached to an ALB carry no charge. This is the one item on this list that costs nothing and was simply not done.

### 1.2 Make API Gateway the only route to the application

**Now.** The ALB is internet-facing with a security group accepting 80 and 443 from `0.0.0.0/0`. Anything configured at API Gateway, throttling, API keys, request validation, governs only callers who go through it. A client that discovers the ALB's DNS name bypasses all of it.

**Target.** The ALB becomes internal, and API Gateway reaches it through a VPC Link. Because VPC Link for a REST API targets a Network Load Balancer, this means an NLB in front of the internal ALB.

**Cost.** Roughly $16/month for the NLB plus capacity units, on top of the existing ALB. This is why it was not done: it is most of the budget for a component whose only job is satisfying the integration mechanism.

**Cheaper partial measure.** Require a shared secret header that only API Gateway sends and the application validates, rejecting requests that arrive without it. This does not make the ALB unreachable, but it makes direct calls useless. It is a meaningful improvement for no money.

### 1.3 Enforce tenant isolation in infrastructure, not application code

**Now.** Three DynamoDB tables are partitioned by `tenantId` and carry tenant scoping in the key structure. `tenanthub-tasks` is partitioned by `projectId`, so a task lookup crossing a tenant boundary is prevented only by the application passing a correct project identifier. The task role grants access to whole tables.

**Target.** Two changes. Repartition `tenanthub-tasks` so the partition key carries the tenant, for example a composite `tenantId#projectId`, making cross-tenant access structurally impossible rather than merely incorrect. Then adopt DynamoDB fine-grained access control, scoping IAM to `dynamodb:LeadingKeys` so credentials issued per tenant cannot read another tenant's items even if the application asks them to.

**Cost.** No ongoing cost. The work is a data migration, because changing a partition key is not an in-place operation, plus application changes to the data layer and a credential-vending mechanism for per-tenant scoping.

**Assessment.** This is the gap that matters most for a system calling itself multi-tenant. It is listed below the TLS item only because it costs real engineering time where that one costs nothing.

### 1.4 Scope the DynamoDB endpoint policy

**Now.** The gateway endpoint carries the permissive default policy, so endpoint-level access control adds nothing beyond what the task role already enforces.

**Target.** An endpoint policy restricting access through the endpoint to the `tenanthub-*` tables and the expected principals, giving a second enforcement point that holds even if an IAM policy is later loosened.

**Cost.** None.

### 1.5 Add a web application firewall

**Now.** No WAF on CloudFront or API Gateway. No managed rule protection, no rate-based rules, no IP reputation filtering.

**Target.** AWS WAF with the managed common rule set attached to API Gateway at minimum, and to CloudFront if the frontend warrants it.

**Cost.** Roughly $5/month per web ACL plus $1 per rule per month and per-request charges. Modest in absolute terms and a fifth of this project's budget.

### 1.6 Rotate secrets

**Now.** The Paystack key is in Secrets Manager, which supports automatic rotation, and rotation is not configured. The key is a test key and has never been rotated.

**Target.** A rotation schedule with a Lambda rotation function, which for a third-party API key means coordinating with Paystack's key management rather than a standard database rotation template.

**Cost.** Lambda invocations, effectively nothing at this frequency.

### 1.7 Scan container images

**Now.** No image scanning configured on the ECR repository. Images are built from a base image and pushed with no vulnerability check in the pipeline.

**Target.** ECR basic scanning on push at minimum, with the pipeline failing on critical findings. Enhanced scanning via Inspector for continuous rescanning of already-pushed images.

**Cost.** Basic scanning is free. Enhanced scanning bills per image scanned.

---

## 2. Resilience and availability

### 2.1 Move the tasks into the private subnets

**Now.** Fargate tasks run in the public subnets with public IP addresses. The security group chain is the only thing between the internet and port 3000. The private subnets are provisioned and empty.

**Target.** Tasks in `tenanthub-private-1a` and `tenanthub-private-1b`, with NAT Gateways providing outbound access for ECR pulls, CloudWatch Logs and Paystack API calls. One gateway per Availability Zone, so an AZ failure does not sever egress for the surviving zone.

**Cost.** About $32.85/month per NAT Gateway plus $0.045 per GB processed, so roughly $65/month for the two-AZ arrangement. This single item is more than two and a half times the project's entire budget, which is the whole reason the current topology exists.

**Already in place.** The subnets, their AZ spread, and the DynamoDB endpoint's route table association are all correct, so this migration is a service network configuration change plus NAT provisioning rather than a network redesign. DynamoDB traffic already bypasses the NAT path entirely.

**Partial measure.** An S3 Gateway Endpoint, which is free, would keep ECR layer traffic off the NAT path and reduce the per-GB charge meaningfully, since image layers are the bulk of the egress volume. Worth adding regardless of whether the migration happens, and it is missing today.

### 2.2 Automatic rollback on deployment

**Now.** The GitHub Actions workflow registers a task definition revision and calls `UpdateService`, producing an ECS rolling deploy at 100% minimum and 200% maximum healthy. There is no rollback: a task that passes its health check but behaves incorrectly stays deployed, and recovery is a manual redeploy of the previous revision.

**Target.** Either ECS deployment circuit breaker with rollback enabled, which is the low-effort option and costs nothing, or CodeDeploy blue/green with a second target group, traffic shifting and automatic rollback on CloudWatch alarm.

**Cost.** The circuit breaker is free and is the obvious first step. Blue/green adds a second target group and CodeDeploy, which is free for ECS deployments.

**Assessment.** The deployment circuit breaker is the best effort-to-value item in this entire document after the TLS listener.

### 2.3 Scale on demand rather than on a fixed count

**Now.** Desired count is fixed at 2. No service auto scaling is configured, so the service cannot absorb a traffic increase or shed capacity when idle.

**Target.** Application Auto Scaling on the ECS service, with a target tracking policy on CPU utilisation or ALB request count per target, and sensible minimum and maximum bounds.

**Cost.** Auto scaling itself is free; the scaled capacity is not.

### 2.4 Protect the data

**Now.** DynamoDB point-in-time recovery is not enabled. There are no backups of table contents, and no deletion protection on the tables. The S3 frontend bucket has no versioning.

**Target.** PITR on all four tables, giving continuous backup with restore to any second in the preceding 35 days. Deletion protection on tables and on the ALB. Versioning on the S3 bucket.

**Cost.** PITR bills per GB of table size; at this data volume it is cents per month. Deletion protection and bucket versioning are free.

**Assessment.** For a system holding tenant records this is not optional, and the cost here is genuinely negligible. It is on this list because no real data exists, not because the cost was weighed.

---

## 3. Operability

### 3.1 Alarms and observability

**Now.** CloudWatch Logs receives container output. There are no alarms of any kind. The budget alerts at 50, 80 and 100 percent are the only automated signal in the account. CloudFront standard logging is off.

**Target.** At minimum:

| Alarm | Why |
|---|---|
| ALB 5xx rate | The first sign the application is failing |
| ALB target health count | Tasks dropping out of service |
| ECS running task count below desired | The service cannot maintain capacity |
| DLQ `ApproximateNumberOfMessagesVisible` > 0 | A message failed processing; currently nothing would notice |
| DynamoDB throttled requests | On-demand still throttles above a certain burst |
| Budget threshold | Already configured |

Plus CloudFront and ALB access logging to S3, and structured JSON application logs so CloudWatch Logs Insights queries are useful.

**Cost.** Alarms are $0.10 each per month. The full set above is about $0.60/month. Log storage bills per GB ingested and stored.

**Assessment.** A dead-letter queue nothing watches is a silent failure mode, and that is the clearest example of why this section exists.

### 3.2 Define the environment as code

**Now.** The environment was built imperatively with the AWS CLI. Teardown and spinup are handled by purpose-built shell scripts (`teardown-alb.sh`, `spinup-alb.sh`, `update-apigw-integration.sh`) with no state file. A script that fails partway leaves the environment in a state nothing reconciles automatically.

**Target.** Terraform or CloudFormation defining the whole environment, so `apply` and `destroy` replace the scripts, drift is detectable, and the architecture has a declarative description that cannot disagree with reality.

**Cost.** No ongoing cost. The work is either importing existing resources into state or rebuilding from the definition.

**Assessment.** This is the most significant structural gap in the project. The scripts solve the immediate cost problem and they are not a substitute for infrastructure as code. It was not done because the environment was already built imperatively and has a scheduled teardown date, which made the import work hard to justify. On a project that was continuing, it would come before most of this list.

### 3.3 Automate the frontend deployment

**Now.** Frontend assets are uploaded to S3 by hand and CloudFront invalidated manually. The API has a pipeline; the frontend does not.

**Target.** A GitHub Actions workflow syncing `frontend/` to the bucket and issuing a CloudFront invalidation, using the existing OIDC role with the necessary S3 and CloudFront permissions added.

**Cost.** CloudFront invalidations are free for the first 1,000 paths per month.

### 3.4 Enable ECS Exec for debugging

**Now.** There is no shell access to a running task. When a container misbehaves, CloudWatch Logs and the ECS service event stream are the only evidence available.

**Target.** ECS Exec enabled on the service, with the task role granted the SSM Messages permissions it requires, so `aws ecs execute-command` can open a shell in a running task.

**Cost.** None.

---

## 4. Architecture and scale

### 4.1 Connect the event path to the application

**Now.** The EventBridge, SNS, SQS and DLQ chain is built and verified end to end, with no producer in the application and no consumer. Payments complete synchronously through Paystack's verify call, and the Paystack webhook URL was deliberately never registered.

**Target.** Register the Paystack webhook, have the handler verify the HMAC SHA512 signature and publish a `payment.success` event to the bus, then write an idempotent consumer polling the queue. Add a dead-letter queue to the EventBridge rule target, which currently has none, so an event that cannot reach SNS is not lost.

**Cost.** Negligible at this volume. The work is application code.

**Assessment.** This is deferred rather than missed. The decisions that are expensive to change later, routing, fan-out and failure semantics, are settled and tested; what remains is a producer and a consumer. See [ADR 0010](adr/0010-sqs-with-dlq-for-payment-events.md).

### 4.2 Separate environments

**Now.** One environment. Configuration values are literals in the task definition, so changing one requires a new revision and a service update.

**Target.** Distinct dev and production accounts or at minimum distinct environments, with environment-specific configuration read from the SSM Parameter Store hierarchy that already exists at `/tenanthub/*` and is currently unread. This is the condition under which externalising configuration starts to pay for itself, and it is why those parameters were built.

**Cost.** Duplicated infrastructure, so roughly double whatever the production footprint costs.

### 4.3 Run the environment continuously

**Now.** The ALB and the Fargate tasks are destroyed between working sessions. The environment is unreachable most of the time, the ALB's DNS name changes on every rebuild, and CloudWatch metrics restart from zero each cycle, so there is no continuous history of latency or request volume.

**Target.** A continuously running environment, which is a precondition for most of this document: alarms are meaningless without it, auto scaling has nothing to observe, and no claim about behaviour over time is supportable while each session starts fresh metrics.

**Cost.** Roughly $41/month for the hourly-billed tier at current sizing, against a $25/month budget. See [ADR 0011](adr/0011-teardown-spinup-for-cost-control.md).

---

## What this would cost

Approximate monthly figures at us-east-1 list prices, for the items that carry ongoing cost:

| Item | Monthly |
|---|---|
| Run the environment continuously (ALB, 2 tasks, public IPv4) | ~$41 |
| NAT Gateways, one per AZ | ~$65 |
| NLB for VPC Link | ~$16 |
| WAF web ACL and rules | ~$8 |
| Alarms | ~$0.60 |
| DynamoDB PITR, logs, scanning | a few dollars |
| **Approximate total** | **~$130/month** |

Against a $25/month ceiling. That ratio is the honest summary of this document: the architecture as deployed is not a production system with gaps, it is a learning build that demonstrates production patterns where they are free and documents them where they are not.

## If only three things were done

1. **The HTTPS listener on the ALB** (1.1). Costs nothing, removes an unencrypted hop carrying payment data, and uses a certificate that already exists.
2. **The ECS deployment circuit breaker with rollback** (2.2). Costs nothing, and turns a bad deploy from a manual recovery into an automatic one.
3. **DynamoDB point-in-time recovery** (2.4). Costs cents, and is the difference between recoverable and unrecoverable data loss.

All three are free or near-free, and together they close the gap between a deployment that demonstrates patterns and one that could hold something real.
