import { SandboxPreviewLauncher } from "@/components/sandboxes/sandbox-preview-launcher";
import { DetailPageMissing } from "@/components/ui/detail-page-shell";

// Any page can link here and the launcher calls the API by itself, so what goes
// into the API's path must not be able to name another endpoint.
const SANDBOX_ID = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;

export default async function OpenSandboxPort({
  searchParams,
}: {
  searchParams: Promise<{ sandbox?: string; port?: string; path?: string }>;
}) {
  const { sandbox, port, path } = await searchParams;
  if (!SANDBOX_ID.test(String(sandbox)) || !/^\d{1,5}$/.test(String(port))) {
    return (
      <DetailPageMissing
        message="This address names no port of a sandbox"
        backHref="/sandboxes"
        backLabel="Back to Sandboxes"
      />
    );
  }
  return (
    <SandboxPreviewLauncher
      sandboxId={String(sandbox)}
      port={Number(port)}
      path={typeof path === "string" ? path : "/"}
    />
  );
}
