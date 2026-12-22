import { DNSZoneDetailPage } from "@/components/dns/dns-zone-detail-page";

export default async function DNSZoneRoute({
  params,
}: {
  params: Promise<{ id: string }>;
}) {
  const { id } = await params;
  return <DNSZoneDetailPage id={id} />;
}
