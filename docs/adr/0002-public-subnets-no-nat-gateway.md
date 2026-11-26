# ADR 0002: Place Fargate tasks in public subnets and run no NAT Gateway

**Status:** Accepted
**Date:** 2026-10-06 (recorded retrospectively against the as-built deployment)
**Related:** Diagram 1 (as deployed), ADR 0001 (Fargate over EC2), ADR 0004 (DynamoDB Gateway Endpoint), ADR 0011 (teardown and spinup for cost control), `production-readiness.md`

## Context

The VPC (10.0.0.0/16) carries four subnets across two Availability Zones: two public (10.0.1.0/24, 10.0.2.0/24) and two private (10.0.3.0/24, 10.0.4.0/24). An Internet Gateway is attached, and the public route table carries 0.0.0.0/0 to the IGW. The private subnets use the VPC main route table, which has only the local route.

The conventional placement for an application tier is the private subnets, with outbound internet access provided by a NAT Gateway in a public subnet. The Fargate tasks need outbound access for three things:

1. **Pulling the container image from ECR** at task start.
2. **Calling the Paystack API** over the public internet to initialize and verify payments.
3. **Writing to CloudWatch Logs** via the `awslogs` driver.

DynamoDB traffic is handled separately by a Gateway Endpoint and is not part of this problem (see ADR 0004).

The constraint that forced the decision is cost. The account runs under a $25/month budget. In us-east-1 a NAT Gateway costs $0.045 per hour, about $32.85/month per gateway before a single byte is processed, plus $0.045 per GB processed. One gateway alone exceeds the entire project budget. The architecturally correct multi-AZ version, one gateway per AZ so that an AZ failure does not sever egress, is roughly $65/month, nearly triple the budget.

This is worth stating plainly: the private-subnet design was not rejected because it is wrong. It is correct. It was rejected because its fixed cost floor is larger than the whole project.

## Decision

Run the Fargate tasks in the **public subnets** with `assignPublicIp=ENABLED`, and provision **no NAT Gateway**.

Security is enforced at the security group layer rather than by subnet placement:

- `tenanthub-alb-sg` accepts 80 and 443 from 0.0.0.0/0.
- `tenanthub-app-sg` accepts port 3000 **only from `tenanthub-alb-sg`**, by security group reference rather than by CIDR.

The tasks therefore hold routable public IP addresses but accept no inbound traffic from the internet. The only path to port 3000 is through the load balancer.

The private subnets remain provisioned and empty. They are documented in Diagram 1 as "provisioned, no running workloads" rather than being drawn as if something runs in them.

A consequence worth naming explicitly, because it is counterintuitive and makes a good interview answer: **ingress never touches the Internet Gateway.** Route 53 resolves straight to the ALB, which is already an edge-facing managed service. The IGW exists in this architecture purely to carry outbound egress from the task ENIs to ECR and Paystack. The traffic flow is asymmetric, and the diagram reflects that.

## Alternatives Considered

### Private subnets with a single NAT Gateway

The textbook answer. Tasks hold no public IPs and the only internet-reachable resource is the load balancer.

Rejected on cost: $32.85/month fixed against a $25/month total budget, and a single gateway is also a single-AZ dependency, so it buys the security posture while quietly giving up the availability posture.

### Private subnets with one NAT Gateway per AZ

The production-correct version, removing the single point of failure.

Rejected on cost: roughly $65/month fixed, before data processing charges.

### Private subnets with VPC Interface Endpoints instead of NAT

The interesting alternative, and the one that looked most promising before the arithmetic was done. Interface endpoints for `ecr.api`, `ecr.dkr` and `logs`, plus a Gateway Endpoint for S3 (which ECR uses for layer storage, and which would have to be added, since the VPC carries only the DynamoDB gateway endpoint), would give the tasks private access to the AWS services they need.

Rejected for two independent reasons:

1. **It costs more than the thing it replaces.** Interface endpoints bill at about $0.01 per hour per endpoint per AZ. Three endpoints across two AZs is roughly $43/month, which is more than a single NAT Gateway.
2. **It does not actually solve the problem.** Paystack is a third-party API on the public internet. No VPC endpoint reaches it. A fully private design still needs a NAT Gateway for Paystack traffic alone, so the endpoint spend would have been additive rather than substitutive.

This is the alternative most worth being able to explain aloud, because the obvious instinct ("use endpoints, they are cheaper than NAT") is wrong here on both counts.

### NAT instance on a t3.micro

A self-managed EC2 instance performing source NAT, at roughly $7.50/month with no per-GB processing fee.

Rejected because it reintroduces exactly what ADR 0001 removed: a host to patch, monitor and keep alive, and in this case a host that is a hard single point of failure for all outbound traffic. Trading a managed service for an unmanaged single point of failure to save $25/month is a poor bargain on a project whose operator is one person.

## Consequences

### Positive

- **Fixed networking cost is zero.** No NAT Gateway hourly charge, no per-GB processing charge, and the DynamoDB Gateway Endpoint is free. The entire egress path costs nothing beyond standard data transfer.
- **The cost decision is the most defensible part of the build.** Being able to state the NAT Gateway rate, the endpoint arithmetic, and why the obvious alternative fails is a stronger demonstration of cloud judgement than having silently followed the reference architecture.
- **Security group chaining does the work that subnet placement usually does.** Referencing `tenanthub-alb-sg` as the source rather than a CIDR range means the rule stays correct regardless of what addresses the ALB or the tasks hold.

### Negative

- **The tasks hold public IP addresses.** The security group is the only thing standing between the internet and port 3000. A misconfigured ingress rule is immediately exploitable, where in a private subnet it would still be contained by routing. This is a genuine reduction in defence in depth and should not be dressed up as equivalent.
- **Public IPv4 addresses are now billable.** AWS charges about $0.005 per hour per public IPv4 address. Two tasks running continuously is roughly $7/month, which eats into the saving. The teardown and spinup pattern in ADR 0011 is what keeps this small.
- **The task ENI address changes on every deploy.** Nothing downstream depends on it, but it rules out any design that would allow-list task addresses at a third party.
- **The private subnets are provisioned and empty.** They carry no workloads today, and they are kept rather than removed because they are the destination for the migration in `production-readiness.md`: the subnet layout, the Availability Zone spread and the route table association for the DynamoDB endpoint (ADR 0004) are already correct, so moving the tasks in is a service update rather than a network redesign. They cost nothing. A reader of the diagram will still ask why they are empty, so Diagram 1 captions them "provisioned, no running workloads" rather than leaving it ambiguous.
- **This design does not survive contact with production.** It is acceptable for a portfolio build with no real user data and a hard budget. It is not acceptable for a system holding tenant records under a compliance obligation. The migration path, moving tasks to the private subnets and adding NAT Gateways per AZ, is documented in `production-readiness.md` rather than being hedged here.
