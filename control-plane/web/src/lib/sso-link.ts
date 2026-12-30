/** Names the organization in a sign-in link, as in `/login?org=Acme+Labs`. */
export const SSO_ORGANIZATION_PARAM = "org";

/**
 * The address that takes people straight to an organization's identity
 * provider. It carries the exact name, which is unique. A shortened form such
 * as `acme-labs` could be claimed by someone who creates an organization with
 * that name, and the link would then lead to their identity provider.
 */
export function ssoLinkFor(origin: string, organizationName: string): string {
  const query = new URLSearchParams({
    [SSO_ORGANIZATION_PARAM]: organizationName,
  });
  return `${origin}/login?${query}`;
}
