#!/bin/bash
set -e
source ~/tenanthub-resources.sh

echo "==> Creating ALB..."
aws elbv2 create-load-balancer \
  --name tenanthub-alb \
  --subnets "$PUBLIC_SUBNET_1" "$PUBLIC_SUBNET_2" \
  --security-groups "$ALB_SG" \
  --scheme internet-facing \
  --type application \
  --tags Key=Project,Value=TenantHub

echo "==> Waiting for ALB to become active (~90 seconds)..."
aws elbv2 wait load-balancer-available --names tenanthub-alb

NEW_ALB_ARN=$(aws elbv2 describe-load-balancers \
  --names tenanthub-alb \
  --query 'LoadBalancers[0].LoadBalancerArn' \
  --output text)

NEW_ALB_DNS=$(aws elbv2 describe-load-balancers \
  --names tenanthub-alb \
  --query 'LoadBalancers[0].DNSName' \
  --output text)

echo "==> Creating listener → Target Group..."
aws elbv2 create-listener \
  --load-balancer-arn "$NEW_ALB_ARN" \
  --protocol HTTP \
  --port 80 \
  --default-actions Type=forward,TargetGroupArn="$TG_ARN"

echo "==> Updating ~/tenanthub-resources.sh with new ARN and DNS..."
sed -i "s|export ALB_ARN=.*|export ALB_ARN=$NEW_ALB_ARN|" ~/tenanthub-resources.sh
sed -i "s|export ALB_DNS=.*|export ALB_DNS=$NEW_ALB_DNS|" ~/tenanthub-resources.sh

source ~/tenanthub-resources.sh

echo ""
echo "✅ ALB ready."
echo "   ARN: $ALB_ARN"
echo "   DNS: $ALB_DNS"
echo ""
echo "Next: scale ECS back up and wait for targets to register:"
echo "  aws ecs update-service --cluster tenanthub-cluster --service tenanthub-api --desired-count 2"
echo "  aws elbv2 describe-target-health --target-group-arn $TG_ARN"
