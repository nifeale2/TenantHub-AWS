# ADR 0011: Tear down and recreate hourly-billed resources between working sessions

**Status:** Accepted
**Date:** 2026-10-13 (recorded retrospectively against the as-built deployment)
**Related:** All diagrams, ADR 0001 (Fargate over EC2), ADR 0002 (public subnets, no NAT Gateway), ADR 0009 (API Gateway in front of the ALB)

## Context

The account runs under a $25/month budget. The deployment is worked on in sessions of a few hours, perhaps a few times a week, and sits idle the rest of the time. Nobody depends on it being reachable between sessions.

Most of the architecture costs nothing at rest. DynamoDB on-demand bills per request (ADR 0003). S3 and ECR bill for storage, which is pennies. API Gateway, SQS, SNS and EventBridge bill per request or per message. CloudFront bills for transfer. None of these need managing.

Three things bill by the hour regardless of traffic, and together they account for essentially the entire budget:

| Resource | Rate | Continuous monthly cost |
|---|---|---|
| Application Load Balancer | $0.0225/hour plus LCU charges | about $16.43 base |
| Fargate tasks, 2 at 0.25 vCPU / 0.5 GB | about $0.0123 per task-hour | about $18 |
| Public IPv4 addresses, one per task | $0.005/hour each | about $7 |

Left running, that is roughly $41/month against a $25 ceiling, before anything else. Used for perhaps 30 hours a month, the same resources cost under $5.

The gap between those two figures is the entire decision.

## Decision

Treat the hourly-billed tier as **ephemeral**, created at the start of a session and destroyed at the end, and automate both directions with scripts in `~/TenantHub-AWS/scripts/`:

- `teardown-alb.sh` scales the ECS service to 0 and deletes the ALB and its target group.
- `spinup-alb.sh` recreates the ALB, the target group and the listener.
- `update-apigw-integration.sh` repoints the API Gateway `HTTP_PROXY` integration at the new ALB DNS name and redeploys the `prod` stage.
- `~/tenanthub-resources.sh` holds the resource identifiers and is sourced at the start of each session.

The startup order matters and is not arbitrary: **spin up the ALB, source the resources file, run the API Gateway integration update, then scale ECS to 2.** The integration update has to follow the ALB's creation because it consumes the new DNS name, and the tasks come last so they register against a target group that already exists.

Everything that costs nothing at rest stays provisioned: the VPC and its subnets, security groups, the DynamoDB tables and their data, the ECR repository and images, the S3 bucket, the CloudFront distribution, the API Gateway REST API, the SQS and SNS and EventBridge resources, and all IAM roles. Tearing those down would cost working time and save nothing.

**The Route 53 hosted zone is the deliberate exception.** It bills $0.50/month and is not torn down by the scripts, because deleting a hosted zone destroys every record in it and recreating it issues new name servers, which then have to be updated at the registrar and propagate again. Paying $0.50 to avoid a registrar round trip every session is correct, and it is the one standing charge the teardown pattern accepts.

## Alternatives Considered

### Leave everything running

The normal arrangement for a real environment, and the one that makes the deployment demonstrable at any moment.

Rejected at roughly $41/month against a $25 ceiling. It is not affordable, and that is the end of the analysis.

### Scale ECS to zero but keep the ALB

Simpler: one command down, one command up, and no DNS name changes, so the API Gateway integration stays valid and nothing downstream has to be repointed.

Rejected because the ALB is the single largest hourly item at about $16.43/month, and it is the one that keeps billing with no tasks behind it to serve. Removing only the tasks saves the smaller half of the cost while leaving the larger half running. This alternative is genuinely tempting for the operational simplicity it buys, and the cost difference is what decides it.

### Infrastructure as code for the whole environment

Define everything in Terraform or CloudFormation and run `apply` and `destroy` around each session, rather than maintaining purpose-built shell scripts.

Rejected for this project, but it is the right answer in general and the honest assessment is that the scripts are the weaker approach. The whole environment was built imperatively with the CLI, so adopting IaC now would mean importing existing state or rebuilding from scratch, which is a substantial piece of work aimed at a deployment with a scheduled teardown date. The scripts solve the immediate problem. They do not give the environment a declarative definition, which is what a real project of this shape should have.

## Consequences

### Positive

- **Running cost falls by roughly eight times.** Roughly $41/month continuous becomes under $5/month at actual usage, which is what keeps the project inside its budget.
- **The teardown and rebuild path is exercised constantly.** Recreating the load balancing tier dozens of times, rather than once, is what surfaced the ordering dependency between the ALB, the API Gateway integration and the ECS service. That dependency would otherwise have been discovered during a real incident.
- **The scripts are the operational documentation.** `spinup-alb.sh` is an executable description of what the serving tier consists of, which is more reliable than prose that drifts from reality.
- **State and data survive.** Because only the hourly tier is ephemeral, DynamoDB contents, images in ECR and frontend objects in S3 persist across cycles, so a session starts with the environment in a known state rather than empty.

### Negative

- **The ALB DNS name changes on every spinup, and things downstream depend on it.** This is the root cost of the decision. The API Gateway integration embeds the DNS name and must be repointed and the stage redeployed, which is the only reason `update-apigw-integration.sh` exists. Anything else that ever references the ALB directly becomes another thing to update. Because API Gateway is the public entry point for the API (ADR 0009), skipping the step leaves the gateway proxying to a host that no longer exists and the API down for clients until it is run.
- **The environment is unreachable between sessions, which has a real portfolio cost.** A reviewer who opens a link outside a session finds nothing running. For a project whose purpose is demonstrating capability to people who were not there, that matters, and it is the main reason the demo video and the screenshot audit are load-bearing deliverables rather than nice extras.
- **Recreated resources are not identical resources.** A new ALB means a new ARN, a new DNS name and a fresh set of CloudWatch metrics. There is no continuous history of latency or request counts across sessions, because each cycle starts a new resource's metrics from zero. Any claim about the deployment's behaviour over time is unsupportable.
- **The scripts are imperative and have no state file.** If a script fails halfway, the environment is left in a partial state that nothing can reconcile automatically, and recovery is manual. This is precisely the failure mode declarative IaC exists to prevent, and it is the cost of the alternative rejected above.
- **Teardown depends on remembering to run it.** Nothing enforces it. A forgotten teardown is roughly $1.35/day of unnoticed spend, which is why the budget alerts at 50, 80 and 100 percent are the real backstop rather than the scripts themselves.
- **The pattern only works because nothing depends on the deployment.** It is a direct consequence of this being a portfolio environment with no users, and it does not generalise. Saying so is better than implying this is a production cost-optimisation technique.

## Sources

- Application Load Balancer pricing: [ALB vs NLB pricing](https://spendark.com/blog/alb-vs-nlb-pricing/)
