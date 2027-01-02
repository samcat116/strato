import type { ServiceBucketSite } from "@/lib/api/platform-services";

export function bucketWorkflow(site: Pick<ServiceBucketSite, "endpoint" | "roleArn">) {
  const quote = (value: string) => "'" + value.replaceAll("'", "'\\''") + "'";
  return [
    "# Refresh the JWT-SVID file with audience strato-object-storage.",
    "export AWS_WEB_IDENTITY_TOKEN_FILE=/run/secrets/storage.jwt",
    "export AWS_REGION=us-east-1",
    "export AWS_ROLE_ARN=" + quote(site.roleArn),
    "export AWS_ENDPOINT_URL_STS=" + quote(site.endpoint),
    "export AWS_ENDPOINT_URL_S3=" + quote(site.endpoint),
  ].join("\n");
}
