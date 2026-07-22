#!/usr/bin/env bash
# Read-only AWS cost audit for ap-south-1.
# Requires: aws cli v2 (or v1), jq. Needs read-only permissions:
#   ce:GetCostAndUsage, freetier:GetFreeTierUsage, ecs:*, rds:Describe*,
#   elasticloadbalancing:Describe*, cloudwatch:GetMetricStatistics,
#   logs:DescribeLogGroups, s3:List*/GetBucket*, kms:ListKeys/DescribeKey,
#   secretsmanager:ListSecrets, ecr:Describe*, ec2:DescribeAddresses
# Makes NO mutating calls.
set -uo pipefail
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-ap-south-1}"
USD_INR="${USD_INR:-96.55}"
MONTH_START=$(date +%Y-%m-01)
TODAY=$(date +%Y-%m-%d)
OUT="${1:-aws-cost-audit-$(date +%Y%m%d).txt}"

section() { echo -e "\n============ $1 ============"; }

{
echo "AWS cost audit — account $(aws sts get-caller-identity --query Account --output text) — $TODAY (₹${USD_INR}/USD)"

section "1. Cost Explorer: month-to-date by service (USD)"
aws ce get-cost-and-usage --region us-east-1 \
  --time-period Start="$MONTH_START",End="$TODAY" \
  --granularity MONTHLY --metrics UnblendedCost \
  --group-by Type=DIMENSION,Key=SERVICE \
  --query 'ResultsByTime[0].Groups[].[Keys[0],Metrics.UnblendedCost.Amount]' \
  --output text | sort -k2 -rn

section "1b. Credits / free tier"
aws ce get-cost-and-usage --region us-east-1 \
  --time-period Start="$MONTH_START",End="$TODAY" \
  --granularity MONTHLY --metrics NetUnblendedCost UnblendedCost \
  --filter '{"Dimensions":{"Key":"RECORD_TYPE","Values":["Credit","Refund","Discount"]}}' \
  --output json 2>/dev/null || echo "(no credit records / no permission)"
aws freetier get-free-tier-usage --region us-east-1 --output table 2>/dev/null \
  || echo "freetier API unavailable — check console: Billing > Free Tier"

section "2. ECS / Fargate"
for c in $(aws ecs list-clusters --query 'clusterArns[]' --output text); do
  echo "Cluster: $c"
  for s in $(aws ecs list-services --cluster "$c" --query 'serviceArns[]' --output text); do
    aws ecs describe-services --cluster "$c" --services "$s" \
      --query 'services[0].{name:serviceName,desired:desiredCount,running:runningCount,launchType:launchType,capacity:capacityProviderStrategy,taskDef:taskDefinition}' --output json
    TD=$(aws ecs describe-services --cluster "$c" --services "$s" --query 'services[0].taskDefinition' --output text)
    aws ecs describe-task-definition --task-definition "$TD" \
      --query 'taskDefinition.{cpu:cpu,memory:memory,containers:containerDefinitions[].{name:name,cpu:cpu,mem:memory}}' --output json
  done
done
echo "# Fargate ap-south-1 pricing: vCPU \$0.04862/hr, GB \$0.00532/hr (Spot ~70% less)"
echo "# monthly = (cpu/1024 * 0.04862 + mem/1024 * 0.00532) * 730 * desiredCount"

section "3. RDS"
aws rds describe-db-instances --query 'DBInstances[].{id:DBInstanceIdentifier,class:DBInstanceClass,engine:Engine,ver:EngineVersion,storageGB:AllocatedStorage,storageType:StorageType,multiAZ:MultiAZ,backupDays:BackupRetentionPeriod,status:DBInstanceStatus}' --output table

section "4. Load balancers (+ LCU usage MTD)"
aws elbv2 describe-load-balancers --query 'LoadBalancers[].{name:LoadBalancerName,type:Type,scheme:Scheme,created:CreatedTime}' --output table
for lb in $(aws elbv2 describe-load-balancers --query 'LoadBalancers[].LoadBalancerArn' --output text); do
  dim=$(echo "$lb" | sed 's|.*loadbalancer/||')
  echo "LCUs (hourly avg, MTD) for $dim:"
  aws cloudwatch get-metric-statistics --namespace AWS/ApplicationELB \
    --metric-name ConsumedLCUs --dimensions Name=LoadBalancer,Value="$dim" \
    --start-time "${MONTH_START}T00:00:00Z" --end-time "${TODAY}T00:00:00Z" \
    --period 86400 --statistics Sum --query 'Datapoints[].Sum' --output text
done
echo "# ALB ap-south-1: \$0.0239/hr fixed (~\$17.45/mo) + \$0.0119 per LCU-hr"

section "5. CloudWatch log groups (flag Never expire)"
aws logs describe-log-groups \
  --query 'logGroups[].{name:logGroupName,retentionDays:retentionInDays,storedBytes:storedBytes}' --output table
echo "# retentionDays = None  ==> NEVER EXPIRES (flag). Storage \$0.0276/GB-mo in ap-south-1"

section "6. S3 buckets"
for b in $(aws s3api list-buckets --query 'Buckets[].Name' --output text); do
  echo "--- $b"
  aws s3api get-bucket-location --bucket "$b" --output text
  aws s3api get-object-lock-configuration --bucket "$b" --output json 2>/dev/null || echo "ObjectLock: none"
  aws s3 ls "s3://$b" --recursive --summarize 2>/dev/null | tail -2
done

section "7. KMS / Secrets Manager / ECR"
aws kms list-keys --query 'Keys[].KeyId' --output text | tr '\t' '\n' | while read -r k; do
  aws kms describe-key --key-id "$k" \
    --query 'KeyMetadata.{id:KeyId,managed:KeyManager,state:KeyState,desc:Description}' --output text
done
echo "# Customer-managed KMS key: \$1/mo each"
aws secretsmanager list-secrets --query 'SecretList[].{name:Name,lastAccessed:LastAccessedDate}' --output table
echo "# Secret: \$0.40/mo each + \$0.05/10k API calls"
aws ecr describe-repositories --query 'repositories[].repositoryName' --output text | tr '\t' '\n' | while read -r r; do
  echo "--- $r"
  aws ecr describe-images --repository-name "$r" \
    --query 'sort_by(imageDetails,&imagePushedAt)[].{pushed:imagePushedAt,sizeMB:to_string(imageSizeInBytes)}' \
    --output text | awk '{s+=$2; n++} END {printf "images:%d totalMB:%.0f\n", n, s/1024/1024}'
  aws ecr get-lifecycle-policy --repository-name "$r" --query lifecyclePolicyText --output text 2>/dev/null || echo "NO lifecycle policy (old images accumulate)"
done
echo "# ECR storage: \$0.10/GB-mo"

section "8. Waste checks"
echo "Unattached EIPs (billed ~\$3.65/mo each):"
aws ec2 describe-addresses --query 'Addresses[?AssociationId==null].[PublicIp,AllocationId]' --output text
echo "Unattached EBS volumes:"
aws ec2 describe-volumes --filters Name=status,Values=available --query 'Volumes[].[VolumeId,Size,VolumeType]' --output text
echo "Old snapshots (self-owned):"
aws ec2 describe-snapshots --owner-ids self --query 'Snapshots[].[SnapshotId,VolumeSize,StartTime]' --output text | head -20

} | tee "$OUT"
echo -e "\nSaved to $OUT"
