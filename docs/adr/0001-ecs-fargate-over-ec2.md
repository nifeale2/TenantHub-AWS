# ADR 0001: Run the API on ECS Fargate instead of EC2 with Auto Scaling

**Status:** Accepted
**Date:** 2026-10-06 (recorded retrospectively against the as-built deployment)
**Related:** Diagram 1 (as deployed), ADR 0002 (public subnets, no NAT Gateway), ADR 0011 (teardown and spinup for cost control)

## Context

TenantHub's API is a single stateless Node.js/Express service packaged as a Docker image, listening on port 3000 behind an Application Load Balancer. It holds no local state: all persistence is in DynamoDB, and all secrets are injected from Secrets Manager at task start. Traffic is bursty and low, driven by testing and demonstration rather than real users.

Three forces shaped the choice of compute platform:

1. **A single operator and no ops function.** Every recurring maintenance task falls to one person. Work that does not demonstrate architecture is work that costs the project twice.
2. **A hard cost ceiling.** The account runs under a $25/month budget with alerts at 50, 80 and 100 percent. Anything carrying a fixed hourly floor had to justify that floor.
3. **A requirement to expose container orchestration primitives.** The deployment needs to make task definitions, services, target groups and IAM task roles visible rather than abstracting them away.

The comparison here is not theoretical. The EC2 path was built and operated first: a launch template, an Auto Scaling Group with min 1, max 3 and desired 2 across two Availability Zones, a target group health-checking `/health`, and user data that installed Docker and started the container on boot. It was tested by terminating an instance and confirming the ASG replaced it while the load balancer stayed healthy. The friction recorded below was observed on a running deployment, not predicted.

The friction that mattered:

- **User data is a poor deployment mechanism.** Shipping a new image version means replacing instances or connecting over SSH to pull and restart. Neither is something an automated pipeline should be doing.
- **Three components to keep healthy instead of one.** The host operating system, the Docker daemon and the container each carry their own failure modes and their own patch cadence.
- **AMI lifecycle becomes recurring operator work.** Amazon Linux 2023 base images move, and keeping a launch template current has no payoff for a service this small.

## Decision

Run the API on **ECS Fargate**: two tasks at 256 CPU units (0.25 vCPU) and 512 MB memory, inside the existing VPC, fronted by the same Application Load Balancer.

Supporting choices that follow from it:

- `awsvpc` network mode, which is mandatory on Fargate. Each task receives its own ENI and its own security group membership.
- A **new target group with target type `ip`** (`tenanthub-tg-fargate`), replacing the original `instance` target group. Fargate registers task ENI addresses rather than instance IDs, so the existing target group could not be reused.
- Deployment configuration of `minimumHealthyPercent=100` and `maximumPercent=200`, producing a rolling deploy with no capacity dip.
- Two IAM roles with separated concerns: `ecsTaskExecutionRole` for what the ECS agent needs (pull from ECR, read the Paystack secret, write to CloudWatch Logs) and `ecsTaskRole-tenanthub` for what the application code needs at runtime (DynamoDB only).

## Alternatives Considered

### EC2 with Auto Scaling Group

Built, operated, then replaced. Cheaper per task-hour: a `t3.micro` runs about $0.0104/hour on demand, so two instances are roughly $15/month at list price, and free tier allowances reduced that further on this account.

Rejected because the saving bought nothing useful at this scale. The ASG was managing two instances running one container each, so there was no bin-packing economy to recover, and the operational surface of host patching plus a user-data-based rollout was out of proportion to one small service. The deciding factor was deployment mechanics: a pipeline that registers a new task definition revision is a clean handoff to the platform, while a pipeline that cycles instances to pick up a new image is not.

### ECS on EC2 capacity

Retains the ECS control plane and all its primitives while running tasks on self-managed instances, recovering the per-vCPU price difference and allowing bin-packing across hosts.

Rejected because it keeps the AMI lifecycle and adds the ECS agent as a fourth component to keep healthy, in exchange for an economy that only materialises when many tasks share a host. With one service and two small tasks there is nothing to bin-pack.

## Consequences

### Positive

- **No host to operate.** No SSH access to manage, no AMI to track, no operating system patching, no Docker daemon to supervise.
- **Deployment became a first-class API call.** Shipping a new version is a task definition revision plus an `UpdateService` call, which is what the GitHub Actions workflow drives. This is the largest practical gain over the EC2 path.
- **Per-task security groups.** Because `awsvpc` gives each task its own ENI, the load balancer to application security group chain applies to the task itself rather than to a shared host.
- **Clean IAM separation.** The execution role and the task role split what the platform needs from what the application code needs, a distinction that is harder to express when a single EC2 instance profile serves both.

### Negative

- **A higher cost floor than self-managed EC2.** At 0.25 vCPU and 0.5 GB a task costs about $0.0123/hour, so two tasks running continuously are roughly $18/month at list price, against roughly $15/month for two `t3.micro` instances. EC2 also carries a free tier instance-hour allowance that Fargate does not, so on a free tier account the practical gap is wider than the list prices suggest. Actual spend during the build was largely absorbed by free tier credits, but the structural point stands and is the direct cause of ADR 0011: the service is scaled to zero between sessions rather than left running.
- **Deploys briefly double the running cost.** With `maximumPercent=200` a rolling deploy runs up to four tasks at once. Negligible at this size, but it is a real multiplier at scale and worth stating rather than discovering.
- **No shell on the workload.** There is no `docker exec` and no SSH. ECS Exec was not enabled, so all runtime debugging goes through CloudWatch Logs. When a task fails to start, the service event stream and the log group are the only available evidence.
- **The original target group had to be rebuilt.** Switching from `instance` to `ip` target type is not an in-place change on an existing target group, so a new one was created and the listener repointed. This is the kind of detail invisible in a finished architecture diagram that costs real time during a migration.
- **Task sizing is a floor, not a measurement.** 256/512 is the smallest viable Fargate configuration, chosen because the service is light, not because it was load tested. Any claim about headroom would be unsupported.
