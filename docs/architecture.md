# TenantHub Architecture

This document describes the TenantHub deployment on AWS **as it is actually built**. It is a description, not a proposal: everything here exists in account `523516319177` in `us-east-1`, and where the deployment differs from what a production system would do, it says so and points at [`production-readiness.md`](production-readiness.md).

The reasoning behind each choice lives in the [Architecture Decision Records](adr/README.md). This document says what the system is; the ADRs say why it is not something else.

## What TenantHub is

A multi-tenant SaaS property and project management platform. Tenants own projects, projects own tasks, and payments are taken through Paystack. The application is a Node.js/Express API with a static frontend, packaged as a container and deployed to AWS.

The application code is a fork of an upstream repository and was not written as part of this work. **The architecture, the infrastructure and the deployment pipeline are the subject of this project**, and the application is the workload they carry.

## System overview

| Layer | Services |
|---|---|
| Edge | Route 53, ACM, CloudFront, API Gateway |
| Compute | ECS Fargate, ECR |
| Load balancing | Application Load Balancer, target group |
| Data | DynamoDB (4 tables), S3 |
| Configuration | Secrets Manager, SSM Parameter Store |
| Asynchronous | EventBridge, SNS, SQS with DLQ |
| Network | VPC, 4 subnets, Internet Gateway, DynamoDB Gateway Endpoint, 4 security groups |
| Identity | IAM roles, GitHub OIDC identity provider |
| Delivery | GitHub Actions |
| Observability | CloudWatch Logs |

Two custom domains sit under the registered domain `ale.name.ng`:

- `tenanthub.ale.name.ng` — the frontend, served by CloudFront
- `api.ale.name.ng` — the API, served by API Gateway

## Network

A single VPC, `10.0.0.0/16`, spanning two Availability Zones.

| Subnet | CIDR | AZ | Public |
|---|---|---|---|
| `tenanthub-public-1a` | 10.0.1.0/24 | us-east-1a | Yes |
| `tenanthub-public-1b` | 10.0.2.0/24 | us-east-1b | Yes |
| `tenanthub-private-1a` | 10.0.3.0/24 | us-east-1a | No |
| `tenanthub-private-1b` | 10.0.4.0/24 | us-east-1b | No |

The public route table carries `10.0.0.0/16` local and `0.0.0.0/0` to the Internet Gateway. **There is no NAT Gateway.** The private subnets are provisioned and carry no running workloads; they are the destination for the migration described in `production-readiness.md`, which is why their layout, AZ spread and endpoint route association are already correct. See [ADR 0002](adr/0002-public-subnets-no-nat-gateway.md).

A **DynamoDB Gateway Endpoint** is associated with both the public route table and the main route table. It works by route table entry rather than by network interface: the destination is an AWS-managed prefix list naming DynamoDB's address ranges, and the target is the endpoint. See [ADR 0004](adr/0004-dynamodb-gateway-endpoint.md).

### Security groups

| Group | Inbound |
|---|---|
| `tenanthub-alb-sg` | 80 and 443 from `0.0.0.0/0` |
| `tenanthub-app-sg` | 3000 from `tenanthub-alb-sg` (security group reference, not CIDR) |
| `tenanthub-db-sg` | Unused; created when a relational data store was under consideration |
| `default` | VPC default, unused |

Because the Fargate tasks run in the public subnets with public IP addresses, **the security group chain is what protects the application, not subnet placement**. The only route to port 3000 is from the load balancer.

## Compute

An ECS cluster `tenanthub-cluster` runs the service `tenanthub-api` on **Fargate**:

- Task definition `tenanthub-api`, 256 CPU units (0.25 vCPU) and 512 MB memory
- Desired count 2, one task per Availability Zone
- `awsvpc` network mode, so each task holds its own ENI and security group membership
- `assignPublicIp=ENABLED`
- Rolling deployment at `minimumHealthyPercent=100` and `maximumPercent=200`
- Container logs to the CloudWatch log group `/ecs/tenanthub-api` via the `awslogs` driver

Container images are stored in the ECR repository `tenanthub-api`. A task definition references an image by URI; it never pushes one. See [ADR 0001](adr/0001-ecs-fargate-over-ec2.md).

## Load balancing

An internet-facing Application Load Balancer fronts the service, with target group `tenanthub-tg-fargate` of target type **`ip`**. Fargate registers task ENI addresses rather than instance IDs, which is why the target group is `ip` rather than `instance`.

The ALB carries an **HTTP:80 listener only**. There is no HTTPS listener, although an issued ACM wildcard certificate for `*.ale.name.ng` exists in the account and is in use by CloudFront. Correcting this is the highest-priority item in `production-readiness.md`.

The ALB is destroyed and recreated between working sessions, so its DNS name is not stable. See [ADR 0011](adr/0011-teardown-spinup-for-cost-control.md).

## Data

Four DynamoDB tables, all **on-demand (PAY_PER_REQUEST)** with no secondary indexes:

| Table | Partition key | Sort key |
|---|---|---|
| `tenanthub-tenants` | `tenantId` | none |
| `tenanthub-projects` | `tenantId` | `projectId` |
| `tenanthub-tasks` | `projectId` | `taskId` |
| `tenanthub-payments` | `tenantId` | `paymentId` |

Three tables are partitioned by `tenantId` and therefore carry tenant scoping in the key structure. **`tenanthub-tasks` is partitioned by `projectId`**, so task isolation depends on the application passing the correct project identifier rather than on the key schema. See [ADR 0003](adr/0003-dynamodb-over-rds.md).

The frontend's static assets live in the S3 bucket `tenanthub-frontend-523516319177`, which blocks all public access.

## Configuration and secrets

Configuration reaches the container through the task definition in two ways:

- **`secrets`** holds one entry, `PAYSTACK_SECRET_KEY`, resolved from Secrets Manager (`tenanthub/paystack-secret-key`) by the ECS agent at task start.
- **`environment`** holds `TENANTS_TABLE`, `PROJECTS_TABLE`, `TASKS_TABLE`, `PAYMENTS_TABLE`, `AWS_REGION` and `PORT` as literal values.

Resolution of the secret is performed by the **execution** role, not the task role, because it happens in the ECS agent before the container starts.

An SSM Parameter Store hierarchy exists at `/tenanthub/*` holding the table names and a payment callback URL. It is not read by the task definition; it is the configuration store this deployment would externalise into once there is more than one environment. See [ADR 0007](adr/0007-secrets-manager-vs-ssm-parameter-store.md).

## Identity and access

| Role | Trusted by | Grants |
|---|---|---|
| `ecsTaskExecutionRole` | `ecs-tasks.amazonaws.com` | ECR pull, Secrets Manager (`secret:tenanthub/*`), CloudWatch Logs |
| `ecsTaskRole-tenanthub` | `ecs-tasks.amazonaws.com` | DynamoDB only, scoped to `table/tenanthub-*` |
| `github-actions-tenanthub` | GitHub OIDC provider | ECR push, task definition registration, ECS service update |

The split between the execution role and the task role separates **what the platform needs** from **what the application code needs**. Neither can perform the other's job.

`token.actions.githubusercontent.com` is registered as an IAM OIDC identity provider. The `github-actions-tenanthub` trust policy constrains the token's `sub` claim to this repository, which is the entire security boundary for CI access to the account. See [ADR 0006](adr/0006-oidc-over-static-access-keys.md).

## Request paths

The traffic flows are easier to reason about as paths than as a component list, and two of them are asymmetric in ways a diagram alone does not convey.

### Frontend delivery

```
Browser → tenanthub.ale.name.ng (Route 53)
        → CloudFront distribution
        → S3 bucket tenanthub-frontend-523516319177 (via OAC)
```

The bucket is private. CloudFront reaches it using **Origin Access Control**, which signs origin requests with SigV4; the bucket policy authorises the CloudFront service principal with an `AWS:SourceArn` condition naming this distribution. Nothing else can read the bucket, so CloudFront is the only path to the content rather than merely the intended one. See [ADR 0008](adr/0008-cloudfront-oac-over-oai.md).

### API request

```
Client → api.ale.name.ng (Route 53)
       → API Gateway REST API, prod stage, {proxy+} resource
       → HTTP_PROXY integration
       → Application Load Balancer (HTTP:80)
       → target group tenanthub-tg-fargate
       → Fargate task, port 3000
```

API Gateway terminates TLS, so clients reach the API over HTTPS even though the ALB listener is plain HTTP. The integration URI embeds the ALB's DNS name, which changes on every rebuild; repointing it is a required step in the session startup sequence.

Two properties of this path are worth stating plainly. The **API Gateway to ALB hop is unencrypted** across the public internet. And the **ALB remains internet-facing**, so a client that discovers its DNS name can bypass API Gateway and whatever controls are configured there. See [ADR 0009](adr/0009-api-gateway-in-front-of-alb.md).

### Ingress does not use the Internet Gateway

Worth isolating because it is counterintuitive. Route 53 resolves to edge-facing managed services, CloudFront and API Gateway, and the ALB is itself edge-facing. **No inbound request traverses the Internet Gateway.** The IGW exists in this architecture purely to carry outbound egress from the task ENIs.

### Egress

```
Fargate task → Internet Gateway → ECR (image pull), Paystack API, CloudWatch Logs
Fargate task → DynamoDB Gateway Endpoint → DynamoDB
```

DynamoDB traffic leaves via the gateway endpoint and never touches the public path. Everything else goes out through the IGW, which is only possible because the tasks hold public IP addresses. In a private-subnet deployment this egress is exactly what would require a NAT Gateway.

### Payments

The live payment flow is **synchronous**. The application calls Paystack's initialize endpoint, the client completes payment, and the application calls verify and acts on the response. The Paystack webhook URL was never registered, so there is no inbound callback from the payment provider.

### Event path

```
aws events put-events → EventBridge bus tenanthub-events
                      → rule tenanthub-payment-success (pattern match)
                      → SNS topic tenanthub-events
                      → ├─ email subscription
                        └─ SQS queue tenanthub-payment-events (raw message delivery)
                             └─ redrive after 3 receives → tenanthub-payments-dlq
```

This chain is built, verified end to end and **not yet connected to the application**. Events are published directly rather than by the payment handler, and no consumer polls the queue. It is infrastructure laid ahead of the first consumer so that routing, fan-out and failure semantics are settled before anything depends on them. A separate scheduled rule, `tenanthub-hourly-healthcheck`, sits on the default bus because EventBridge scheduled rules cannot attach to a custom bus. See [ADR 0010](adr/0010-sqs-with-dlq-for-payment-events.md).

### Deployment

```
push to main → GitHub Actions (ci.yml)
             → Test
             → assume github-actions-tenanthub via OIDC
             → Build and push image to ECR
             → Register task definition revision
             → UpdateService on tenanthub-api
             → ECS rolling deploy
```

No AWS-side CI/CD resources exist: no CodePipeline, no CodeBuild, no artifact bucket. No long-lived AWS credentials are stored in GitHub. The test job gates the build, so a failing test stops the pipeline before the ECR push. See [ADR 0005](adr/0005-github-actions-over-codepipeline.md).

The **frontend has no pipeline**. Objects are uploaded to S3 and CloudFront invalidated manually.

## Environment lifecycle

The deployment is not continuously running. Resources that bill by the hour are created at the start of a working session and destroyed at the end; everything that costs nothing at rest stays provisioned.

**Ephemeral:** the ALB, its target group and listener, and the Fargate tasks (service scaled to 0).

**Persistent:** the VPC and subnets, security groups, DynamoDB tables and their data, ECR images, the S3 bucket and its objects, the CloudFront distribution, the API Gateway REST API, SQS, SNS, EventBridge, all IAM roles, and the Route 53 hosted zone.

Startup order, which is not arbitrary:

```bash
./spinup-alb.sh                    # recreate ALB, target group, listener
source ~/tenanthub-resources.sh    # load resource identifiers
./update-apigw-integration.sh      # repoint API Gateway at the new ALB DNS, redeploy prod
aws ecs update-service --cluster tenanthub-cluster \
  --service tenanthub-api --desired-count 2
```

The API Gateway update must follow the ALB's creation because it consumes the new DNS name, and the tasks come last so they register against a target group that already exists. The Route 53 hosted zone is deliberately never torn down. See [ADR 0011](adr/0011-teardown-spinup-for-cost-control.md).

## Built ahead of need

Several components are in place and verified without yet carrying production work. They are listed together so that a reader is not left guessing which parts of the architecture are live:

| Component | State |
|---|---|
| Private subnets | Provisioned and empty; the destination for the private-subnet migration |
| SSM Parameter Store hierarchy | Populated; not read by the task definition |
| API Gateway validation, throttling, API keys, usage plans | Available; none configured |
| Event path (EventBridge, SNS, SQS, DLQ) | Routing verified end to end; no producer in the application, no consumer |
| `tenanthub-hourly-healthcheck` rule | Scheduled; no target attached |

The diagrams reflect this distinction rather than drawing everything as live. Diagram 1 greys out SSM Parameter Store with no arrows, and captions the private subnets as provisioned with no running workloads.

## Known limitations

Collected here so a reader does not have to assemble them from the ADRs. The target design for each is in [`production-readiness.md`](production-readiness.md).

- **The ALB has no HTTPS listener.** The API Gateway to ALB hop is unencrypted across the public internet.
- **The ALB is internet-facing**, so API Gateway's controls can be bypassed by addressing it directly.
- **Tenant isolation is an application property.** The tasks table is not partitioned by tenant, and the task role grants whole-table access rather than using leading-key access control.
- **No automatic rollback on deploy.** A task that passes its health check but behaves incorrectly stays deployed.
- **No CloudWatch alarms**, including on DLQ depth and on budget thresholds.
- **The DynamoDB endpoint policy is the permissive default**, so endpoint-level access control adds nothing beyond the task role.
- **No S3 Gateway Endpoint**, although ECR stores image layers in S3 and the endpoint is free.
- **No WAF** on either CloudFront or API Gateway.
- **The environment is defined by imperative shell scripts**, not infrastructure as code. A script that fails halfway leaves a partial state that nothing reconciles automatically.
- **The frontend deployment is manual.**

## Decision records

| # | Decision |
|---|---|
| [0001](adr/0001-ecs-fargate-over-ec2.md) | ECS Fargate instead of EC2 with Auto Scaling |
| [0002](adr/0002-public-subnets-no-nat-gateway.md) | Public subnets, no NAT Gateway |
| [0003](adr/0003-dynamodb-over-rds.md) | DynamoDB instead of a relational database |
| [0004](adr/0004-dynamodb-gateway-endpoint.md) | DynamoDB via VPC Gateway Endpoint |
| [0005](adr/0005-github-actions-over-codepipeline.md) | GitHub Actions instead of CodePipeline and CodeBuild |
| [0006](adr/0006-oidc-over-static-access-keys.md) | OIDC federation instead of static access keys |
| [0007](adr/0007-secrets-manager-vs-ssm-parameter-store.md) | Secrets Manager for secrets, plain environment variables for config |
| [0008](adr/0008-cloudfront-oac-over-oai.md) | CloudFront Origin Access Control instead of OAI |
| [0009](adr/0009-api-gateway-in-front-of-alb.md) | API Gateway in front of the ALB |
| [0010](adr/0010-sqs-with-dlq-for-payment-events.md) | EventBridge, SNS and SQS with a dead-letter queue |
| [0011](adr/0011-teardown-spinup-for-cost-control.md) | Teardown and spinup for cost control |
