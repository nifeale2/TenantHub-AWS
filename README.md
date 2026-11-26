# TenantHub on AWS

Infrastructure, deployment and architecture documentation for **TenantHub**, a multi-tenant SaaS project management platform deployed on AWS.

![TenantHub frontend](screenshots/frontend-live-custom-domain.png)

🔗 Live frontend: `https://tenanthub.ale.name.ng` · API: `https://api.ale.name.ng`
*(The environment is torn down between working sessions to stay inside a $25/month budget, so these addresses are not always serving. The reason is [ADR 0011](docs/adr/0011-teardown-spinup-for-cost-control.md).)*

---

## What this repository is

This repository documents **the infrastructure and the reasoning behind it**, not the application. The application is a Node.js/Express API with a static frontend, forked from an upstream repository and used here as the workload. The architecture, the AWS deployment, the CI/CD pipeline and every decision recorded here are the work.

Application source: [`nifeale2/TenantHub-App`](https://github.com/nifeale2/TenantHub-App)

---

## Architecture

![As-deployed architecture](diagrams/01-architecture-as-deployed.png)

A containerised API on **ECS Fargate** behind an **Application Load Balancer**, fronted by **API Gateway**. A static frontend in **S3** served through **CloudFront** with Origin Access Control. Data in **DynamoDB**, reached privately through a **VPC Gateway Endpoint**. Deployment by **GitHub Actions** authenticating with **OIDC federation**, with no stored AWS credentials. An asynchronous event path on **EventBridge, SNS and SQS** with a dead-letter queue.

| | |
|---|---|
| **Region** | us-east-1 |
| **Compute** | ECS Fargate, 2 tasks, 0.25 vCPU / 0.5 GB |
| **Data** | DynamoDB, 4 tables, on-demand |
| **Edge** | Route 53, ACM, CloudFront, API Gateway |
| **CI/CD** | GitHub Actions with OIDC, no static keys |
| **Async** | EventBridge → SNS → SQS with DLQ |
| **Running cost** | Under $6/month at actual usage |

Full description: [`docs/architecture.md`](docs/architecture.md)

---

## Documentation

| Document | What it covers |
|---|---|
| [architecture.md](docs/architecture.md) | The system as deployed: components, request paths, lifecycle |
| [ADRs](docs/adr/README.md) | Eleven architecture decision records, with alternatives and consequences |
| [production-readiness.md](docs/production-readiness.md) | What would change for real tenants, and what each change costs |
| [deployment.md](docs/deployment.md) | How code reaches production, and how to roll it back |
| [runbook.md](docs/runbook.md) | Starting, stopping and operating the environment |
| [troubleshooting.md](docs/troubleshooting.md) | Symptoms, causes and fixes encountered during the build |
| [security.md](docs/security.md) | The security posture, including what is not in place |
| [cost-optimization.md](docs/cost-optimization.md) | What it costs and which decisions cost drove |

---

## Decisions worth reading

The [ADRs](docs/adr/README.md) are the centre of this repository. Each records the forces, the choice, the rejected alternatives and the consequences, including the inconvenient ones. Three that are representative:

**[No NAT Gateway](docs/adr/0002-public-subnets-no-nat-gateway.md).** A NAT Gateway costs about $32.85/month before processing a byte, which exceeds the entire project budget. The tasks run in public subnets with security group chaining instead. The interesting part is that the obvious alternative, VPC interface endpoints, is *more* expensive than the NAT Gateway it would replace and still cannot reach a third-party payment API.

**[OIDC instead of access keys](docs/adr/0006-oidc-over-static-access-keys.md).** No AWS credential is stored outside AWS. The security boundary is the `sub` claim condition on the IAM trust policy, and a wildcard in the wrong position there would be assumable by any GitHub Actions workflow in the world, with no error and no symptom.

**[Teardown and spinup](docs/adr/0011-teardown-spinup-for-cost-control.md).** Hourly-billed resources are destroyed between sessions, taking roughly $41/month to under $5. The cost is that the ALB's DNS name changes every rebuild, which is why the API Gateway integration has to be repointed as part of the startup sequence.

---

## What this demonstrates

- Container orchestration on ECS Fargate: task definitions, services, rolling deployments, target groups, and the execution-role versus task-role separation
- VPC design: subnetting across Availability Zones, route tables, gateway endpoints, and security group chaining by group reference rather than CIDR
- Keyless CI/CD with OIDC federation, and a test gate that stops a failing build before it reaches the registry
- Edge architecture: CloudFront with Origin Access Control, API Gateway as a managed front door, custom domains with ACM
- Event-driven patterns: content-based routing, fan-out, queue decoupling and bounded retry with a dead-letter queue
- Cost engineering under a hard constraint, with the arithmetic documented rather than asserted

---

## Scope and honesty

This is a portfolio build on a $25/month budget with no real tenants. It is not a production system, and the documentation does not pretend otherwise.

Several components are **built ahead of need**: the private subnets the tasks would migrate into, an SSM Parameter Store hierarchy for a second environment, API Gateway's validation and throttling features, and the event path, whose routing is verified end to end while its first consumer is still to be written. Each is recorded as such rather than drawn as live.

Known gaps are listed in [`production-readiness.md`](docs/production-readiness.md) with the cost of closing each one. The summary: the production-correct version of this architecture would cost around $130/month against a $25 ceiling. That ratio is the honest account of why the deployment looks the way it does.

---

## Screenshots

Evidence of the deployment running, in [`screenshots/`](screenshots/). A selection:

| | |
|---|---|
| ![CI pipeline](screenshots/github-actions-pipeline-success.png) | ![CI gate](screenshots/github-actions-test-gate-failure.png) |
| GitHub Actions: test, build, push to ECR, deploy to ECS | The test gate stopping a failing build before the push |
| ![ECS rolling deployment](screenshots/ecs-service-rolling-deployment.png) | ![Event chain](screenshots/sqs-raw-message-received.png) |
| ECS rolling deployment at 100% minimum healthy | A raw event delivered through EventBridge, SNS and SQS |

---

## Repository layout

```
.
├── README.md
├── diagrams/            Six architecture diagrams
├── docs/
│   ├── architecture.md
│   ├── production-readiness.md
│   ├── deployment.md
│   ├── runbook.md
│   ├── troubleshooting.md
│   ├── security.md
│   ├── cost-optimization.md
│   └── adr/             Eleven architecture decision records
├── screenshots/
└── scripts/             Teardown, spinup and integration update scripts
```

---

## Author

**Jesunifemi Ale** — Cloud & DevOps Engineer
[LinkedIn](https://www.linkedin.com/in/ale-jesunifemi/) · nifeale@gmail.com
AWS SAA-C03 · CCNA · AZ-900 · PSM I
