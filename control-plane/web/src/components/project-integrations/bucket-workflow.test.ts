import { expect, it } from "vitest";
import { bucketWorkflow } from "./bucket-workflow";

it("sets both gateway endpoints and shell-quotes values without embedding a token", () => {
  const script = bucketWorkflow({ endpoint: "https://s3.example", roleArn: "role'one" });
  expect(script).toContain("AWS_ENDPOINT_URL_STS='https://s3.example'");
  expect(script).toContain("AWS_ENDPOINT_URL_S3='https://s3.example'");
  expect(script).toContain("AWS_ROLE_ARN='role'\\''one'");
  expect(script).toContain("AWS_WEB_IDENTITY_TOKEN_FILE=");
  expect(script).not.toContain("AWS_SECRET_ACCESS_KEY");
});
