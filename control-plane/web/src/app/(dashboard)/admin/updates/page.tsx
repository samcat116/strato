"use client";

import { PageLoading, SystemAdminRequired } from "@/components/ui/page-states";
import { UpdatesPage } from "@/components/updates";
import { useAuth } from "@/providers";

export default function Page() {
  const { user, isLoading } = useAuth();

  if (isLoading) return <PageLoading />;
  if (!user?.isSystemAdmin) {
    return <SystemAdminRequired task="see what an update changes" />;
  }
  return <UpdatesPage />;
}
