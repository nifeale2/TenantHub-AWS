# Runbook

Operating procedures for the TenantHub environment. For symptom-driven diagnosis, see [`troubleshooting.md`](troubleshooting.md).

The environment is not continuously running. Resources that bill by the hour are created at the start of a working session and destroyed at the end. See [ADR 0011](adr/0011-teardown-spinup-for-cost-control.md).

---

## What is ephemeral and what persists

| Ephemeral, recreated each session | Persistent, never torn down |
|---|---|
| Application Load Balancer | VPC, subnets, route tables, Internet Gateway |
| Target group `tenanthub-tg-fargate` | Security groups |
| ALB listener | DynamoDB tables **and their data** |
| Fargate tasks (service scaled to 0) | ECR repository and images |
| | S3 bucket and objects |
| | CloudFront distribution |
| | API Gateway REST API |
| | SQS, SNS, EventBridge resources |
| | IAM roles and the OIDC provider |
| | Route 53 hosted zone, ACM certificate |

Test data in DynamoDB survives teardown, so a session begins with the environment in a known state rather than empty.

---

## Starting a session

Order matters and is not interchangeable. The API Gateway step consumes the ALB's new DNS name, so it must follow the ALB's creation. The tasks come last so they register against a target group that already exists.

```bash
cd ~/TenantHub-AWS/scripts

# 1. Recreate the ALB, target group and listener
./spinup-alb.sh

# 2. Load resource identifiers into the shell
source ~/tenanthub-resources.sh

# 3. Repoint API Gateway at the new ALB DNS and redeploy the prod stage
./update-apigw-integration.sh

# 4. Bring the service up
aws ecs update-service \
  --cluster tenanthub-cluster \
  --service tenanthub-api \
  --desired-count 2
```

**Skipping step 3 is the most common operational mistake.** The API Gateway integration URI embeds the previous ALB's DNS name. Until it is repointed and the stage redeployed, `api.ale.name.ng` returns errors while the ALB itself is perfectly healthy.

### Confirming the environment is up

```bash
# Tasks running
aws ecs describe-services \
  --cluster tenanthub-cluster \
  --services tenanthub-api \
  --query 'services[0].{Running:runningCount,Desired:desiredCount}'

# Targets registered and healthy
aws elbv2 describe-target-health \
  --target-group-arn $TARGET_GROUP_ARN \
  --query 'TargetHealthDescriptions[].TargetHealth.State'

# Direct to the ALB
curl -s http://$ALB_DNS/health | jq

# Through the public entry point
curl -s https://api.ale.name.ng/health | jq
```

Test both the ALB and the API Gateway paths. They fail independently, and testing only one hides the integration problem described above.

Tasks take roughly 60 to 90 seconds from `update-service` to passing health checks: image pull, container start, then the target group's healthy threshold.

---

## Ending a session

```bash
cd ~/TenantHub-AWS/scripts

# 1. Scale the service to zero
aws ecs update-service \
  --cluster tenanthub-cluster \
  --service tenanthub-api \
  --desired-count 0

# 2. Delete the ALB, listener and target group
./teardown-alb.sh
```

Scale down before deleting the load balancer so tasks deregister cleanly rather than being orphaned behind a vanished target group.

**Forgetting teardown costs roughly $1.35 per day.** The budget alerts at 50, 80 and 100 percent are the backstop, and they are reactive rather than preventive.

---

## Routine operations

### Viewing application logs

```bash
# Follow live
aws logs tail /ecs/tenanthub-api --follow

# Last hour
aws logs tail /ecs/tenanthub-api --since 1h

# Filter
aws logs tail /ecs/tenanthub-api --since 1h --filter-pattern "ERROR"
```

Log streams are prefixed `ecs/` and one exists per task, so a stream ends when its task stops. After a deploy, recent logs are in new streams.

### Scaling the service

```bash
aws ecs update-service \
  --cluster tenanthub-cluster \
  --service tenanthub-api \
  --desired-count 4
```

There is no auto scaling. Desired count is fixed until changed by hand.

### Inspecting data

```bash
aws dynamodb scan --table-name tenanthub-tenants --max-items 10

aws dynamodb query \
  --table-name tenanthub-projects \
  --key-condition-expression "tenantId = :t" \
  --expression-attribute-values '{":t":{"S":"demo-123"}}'
```

`scan` reads the whole table. Acceptable at this data volume and a bad habit at any real scale.

### Publishing a test event

Exercises the EventBridge, SNS and SQS chain end to end. See [ADR 0010](adr/0010-sqs-with-dlq-for-payment-events.md).

```bash
aws events put-events --entries '[{
  "Source": "tenanthub",
  "DetailType": "payment.success",
  "Detail": "{\"tenantId\":\"demo-123\",\"amount\":5000}",
  "EventBusName": "tenanthub-events"
}]'
```

A successful publish returns `FailedEntryCount: 0`. Confirm delivery by checking the subscribed email address and reading the queue:

```bash
aws sqs receive-message \
  --queue-url $SQS_URL \
  --wait-time-seconds 5
```

Nothing consumes this queue, so received messages return to visibility after the timeout and remain until retention expires. Delete them explicitly if you want the queue clean:

```bash
aws sqs receive-message --queue-url $SQS_URL --wait-time-seconds 5 \
  --query 'Messages[0].ReceiptHandle' --output text \
  | xargs -I {} aws sqs delete-message --queue-url $SQS_URL --receipt-handle {}
```

### Rotating the Paystack key

See the configuration section of [`deployment.md`](deployment.md). Updating the secret alone changes nothing for running tasks; a new deployment is required because secrets resolve once at task start.

### Invalidating CloudFront

```bash
aws cloudfront create-invalidation \
  --distribution-id $CLOUDFRONT_DISTRIBUTION_ID \
  --paths "/*"
```

---

## Cost incident response

Triggered by a budget alert, or by noticing the environment was left running.

1. **Check what is running.**

```bash
aws ecs describe-services --cluster tenanthub-cluster --services tenanthub-api \
  --query 'services[0].runningCount'

aws elbv2 describe-load-balancers \
  --query 'LoadBalancers[].{Name:LoadBalancerName,Created:CreatedTime}'
```

2. **Tear down immediately** using the session shutdown procedure above.

3. **Identify the spend.** Billing and Cost Management → Cost Explorer, group by Service, daily granularity. The usual culprits in order of likelihood: an ALB left running, tasks left at desired count 2, and public IPv4 charges that follow the tasks.

4. **Check for orphans.** A failed teardown can leave a load balancer behind without a target group, which keeps billing silently.

```bash
aws elbv2 describe-load-balancers --query 'LoadBalancers[].LoadBalancerArn'
aws elbv2 describe-target-groups --query 'TargetGroups[].TargetGroupArn'
```

---

## Post-teardown cleanup

After the final teardown, the Route 53 hosted zone continues to bill $0.50 per month and is not removed by the scripts. Deleting it destroys every record in the zone and issuing a new zone later means new name servers and a registrar update, which is why it is excluded from the routine teardown. Delete it manually from the Route 53 console when the project is finished with.
