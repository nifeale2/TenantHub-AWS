# ADR 0004: Reach DynamoDB through a VPC Gateway Endpoint

**Status:** Accepted
**Date:** 2026-10-08 (recorded retrospectively against the as-built deployment)
**Related:** Diagram 1 (as deployed), ADR 0002 (public subnets, no NAT Gateway), ADR 0003 (DynamoDB over RDS), `production-readiness.md`

## Context

DynamoDB is a regional service reached over an HTTPS API endpoint, not a host inside the VPC. By default, a task calling `dynamodb.us-east-1.amazonaws.com` resolves a public address and the request leaves the VPC through whatever internet path exists: an Internet Gateway for a task holding a public IP, or a NAT Gateway for one in a private subnet.

Both defaults are unattractive here, for different reasons.

The current deployment runs tasks in the public subnets with public IP addresses (ADR 0002), so DynamoDB traffic would take the Internet Gateway path. That works and costs nothing extra, but it means every read and write of tenant data traverses a public network path to reach a service sitting in the same region as the caller.

The future deployment, with tasks moved into the private subnets, is where the second reason bites. Without an endpoint, DynamoDB would become one more reason to provision a NAT Gateway, at roughly $32.85/month per gateway plus $0.045 per GB processed. Every byte of application database traffic would be metered twice: once by DynamoDB and once by the NAT Gateway carrying it.

A VPC Gateway Endpoint removes both problems and costs nothing. Gateway endpoints exist only for S3 and DynamoDB, carry no hourly charge and no per-GB charge, and work by route table entry rather than by network interface.

## Decision

Create a **Gateway Endpoint** for `com.amazonaws.us-east-1.dynamodb` and associate it with **both the public route table and the VPC main route table**, which is the route table serving the private subnets.

The mechanism is worth stating precisely, because it is the part most often described loosely. A gateway endpoint does not create an ENI and does not change DNS resolution. It adds a route whose **destination is an AWS-managed prefix list** naming DynamoDB's address ranges in the region, and whose **target is the endpoint itself** (`vpce-...`). Traffic matching those ranges leaves via the endpoint rather than via the Internet Gateway. The route table never hardcodes DynamoDB addresses, and AWS maintains the prefix list as the service's address ranges change.

Associating the endpoint with both route tables rather than only the one currently in use is deliberate. It means the private path already exists if tasks are moved into the private subnets later, so that migration does not depend on remembering this step.

## Alternatives Considered

### Take the public path and create no endpoint

The zero-effort option. Tasks already hold public IPs and the Internet Gateway route already exists, so DynamoDB is reachable with no additional configuration and no additional cost.

Rejected because it leaves application data traffic on a public path for no gain, and because it defers a problem rather than solving one. The moment the tasks move into the private subnets, this choice converts directly into a NAT Gateway requirement. A free endpoint that removes a future cost driver is worth creating even while the current topology does not strictly need it.

### Interface endpoint (PrivateLink) for DynamoDB

DynamoDB also supports interface endpoints, which place ENIs with private addresses inside the subnets and can take over the service's DNS name.

Rejected on cost and on fit. Interface endpoints bill roughly $0.01 per hour per endpoint per AZ plus per-GB processing, so across two Availability Zones this would be an ongoing charge for something the gateway endpoint does at no cost. Interface endpoints earn their price when access is needed from outside the VPC, from on-premises networks or peered VPCs through Direct Connect or VPN. Nothing outside this VPC needs to reach DynamoDB privately, so the capability being paid for would go unused.

## Consequences

### Positive

- **Free, and it stays free.** No hourly charge, no data processing charge, no per-AZ multiplication. The cost of this decision is zero at any traffic volume.
- **DynamoDB traffic stays on the AWS network.** Requests from the tasks to DynamoDB no longer depend on a public internet path even though the tasks themselves hold public addresses.
- **It removes DynamoDB from the future NAT Gateway justification.** When the private-subnet migration in `production-readiness.md` happens, database traffic is already handled, so the NAT sizing conversation covers only ECR pulls and outbound Paystack calls.
- **No application change and no DNS change.** The SDK continues to resolve the standard regional endpoint. Routing is the only thing that differs, which means nothing in the application needs to know the endpoint exists.

### Negative

- **It is invisible when it fails.** If a new subnet is created with its own route table and the endpoint is not associated with it, traffic silently falls back to the public path and everything keeps working. There is no error, no alarm and no symptom. The only way to know the endpoint is actually carrying traffic is to inspect the route tables. A correctness property with no failure signal is one that quietly erodes.
- **The endpoint policy is wide open.** Gateway endpoints accept a policy restricting which principals and resources can be reached through them, and this one carries the permissive default. Scoping it to the `tenanthub-*` tables would add a second enforcement point alongside the task role's IAM policy. It was not done, so endpoint-level access control is currently defence in name only.
- **Gateway endpoints are VPC-local by construction.** They cannot be reached from on-premises networks, peered VPCs or other regions. Not a constraint today, and the reason the interface endpoint alternative exists at all.
- **It only covers DynamoDB.** S3 has a gateway endpoint available on the same free terms and the VPC does not have one. ECR stores image layers in S3, so an S3 gateway endpoint would be the natural companion to this decision and is currently missing.
