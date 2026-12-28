"use client";

import { OrganizationInvitations } from "@/components/organization-members/organization-invitations";

import { PasskeysSection, ProfileForm } from "@/components/profile";
import { PageHeader, PageShell } from "@/components/ui/page-header";

export default function ProfilePage() {
  return (
    <PageShell>
      <PageHeader
        title="Profile"
        description="Update your account details and manage the passkeys you sign in with"
      />

      <OrganizationInvitations />
      <ProfileForm />
      <PasskeysSection />
    </PageShell>
  );
}
