#!/bin/bash
set -e
source ~/tenanthub-resources.sh

echo "==> Fetching listener ARN..."
LISTENER_ARN=$(aws elbv2 describe-listeners \
  --load-balancer-arn "$ALB_ARN" \
  --query 'Listeners[0].ListenerArn' \
  --output text 2>/dev/null)

if [ -n "$LISTENER_ARN" ] && [ "$LISTENER_ARN" != "None" ]; then
  echo "==> Deleting listener: $LISTENER_ARN"
  aws elbv2 delete-listener --listener-arn "$LISTENER_ARN"
fi

echo "==> Deleting ALB: $ALB_ARN"
aws elbv2 delete-load-balancer --load-balancer-arn "$ALB_ARN"

echo ""
echo "✅ ALB deleted. Charges stop within the hour."
echo "   Target Group, ECS service, DynamoDB, ECR — all intact."
echo "   Run spinup-alb.sh at the start of your next session."
