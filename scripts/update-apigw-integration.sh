#!/bin/bash
# update-apigw-integration.sh
# To be run immediately after spinup-alb.sh to keep API Gateway
# pointed at the current ALB DNS.
#
# Usage: ~/TenantHub-AWS/scripts/update-apigw-integration.sh

set -e

echo "Loading resources..."
source ~/tenanthub-resources.sh

# Validate required variables are loaded
if [ -z "$API_ID" ] || [ -z "$PROXY_ID" ] || [ -z "$ALB_DNS" ]; then
  echo ""
  echo "ERROR: One or more required variables are not set."
  echo "  API_ID:   '$API_ID'"
  echo "  PROXY_ID: '$PROXY_ID'"
  echo "  ALB_DNS:  '$ALB_DNS'"
  echo ""
  echo "Make sure spinup-alb.sh has run and updated ~/tenanthub-resources.sh first."
  exit 1
fi

echo ""
echo "Updating API Gateway integration..."
echo "  API ID:   $API_ID"
echo "  Proxy ID: $PROXY_ID"
echo "  New ALB:  $ALB_DNS"
echo ""

# Update the HTTP_PROXY integration to point at the new ALB DNS
aws apigateway put-integration \
  --rest-api-id "$API_ID" \
  --resource-id "$PROXY_ID" \
  --http-method ANY \
  --type HTTP_PROXY \
  --integration-http-method ANY \
  --uri "http://$ALB_DNS/{proxy}" \
  --request-parameters '{"integration.request.path.proxy":"method.request.path.proxy"}'

echo "Integration URI updated to: http://$ALB_DNS/{proxy}"

# Redeploy to the prod stage — changes only go live after deployment
aws apigateway create-deployment \
  --rest-api-id "$API_ID" \
  --stage-name prod \
  --description "Updated ALB DNS to $ALB_DNS on $(date +%Y-%m-%d)"

echo ""
echo "Deployment complete."
echo ""
echo "Test your API:"
echo "  curl https://$API_ID.execute-api.$AWS_REGION.amazonaws.com/prod/health"
