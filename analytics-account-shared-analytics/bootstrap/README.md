Create this role in account `542337759160` before deploying either stack.

Purpose:
- lets Terraform assume into the analytics account
- avoids loosening Project5 trust to account root during bootstrap

Options:
- apply the CloudFormation template in this folder while authenticated to account `542337759160`
- or run the AWS CLI commands below with analytics-account credentials

CloudFormation:
```bash
aws cloudformation deploy \
  --stack-name biolake-analytics-bootstrap-role \
  --template-file bootstrap/organization-account-access-role.yaml \
  --parameter-overrides ManagementAccountId=443568785165 RoleName=OrganizationAccountAccessRole
```

Equivalent CLI:
```bash
aws iam create-role \
  --role-name OrganizationAccountAccessRole \
  --assume-role-policy-document file://bootstrap/trust-policy.json

aws iam attach-role-policy \
  --role-name OrganizationAccountAccessRole \
  --policy-arn arn:aws:iam::aws:policy/AdministratorAccess
```

After that:
1. deploy Project5 from `refactors/project5-cross-account-genomics/terraform`
2. deploy Project6 from `refactors/project6-shared-analytics/terraform`

