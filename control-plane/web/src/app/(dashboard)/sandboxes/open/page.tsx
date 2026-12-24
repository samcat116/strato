import { SandboxPreviewLauncher } from "@/components/sandboxes/sandbox-preview-launcher";
import { DetailPageMissing } from "@/components/ui/detail-page-shell";

export default async function OpenSandboxPort({
  searchParams,
}: {
  searchParams: Promise<{ sandbox?: string; port?: string; path?: string }>;
}) {
  const { sandbox, port, path } = await searchParams;
  if (typeof sandbox !== "string" || !/^\d{1,5}$/.test(String(port))) {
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
      sandboxId={sandbox}
      port={Number(port)}
      path={typeof path === "string" ? path : "/"}
    />
  );
}
