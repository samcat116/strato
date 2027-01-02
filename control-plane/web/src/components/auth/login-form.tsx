"use client";

import { errorMessage } from "@/lib/errors";

import { useEffect, useRef, useState } from "react";
import { useSearchParams } from "next/navigation";
import Link from "next/link";
import { Building2, KeyRound, Loader2 } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import {
  Card,
  CardContent,
  CardDescription,
  CardFooter,
  CardHeader,
  CardTitle,
} from "@/components/ui/card";
import { useAuth } from "@/providers";
import { useRegistrationPolicy } from "@/lib/hooks";
import { oidcProvidersApi } from "@/lib/api/oidc-providers";
import {
  rememberPostLoginPath,
  resolvePostLoginPath,
} from "@/lib/post-login-route";
import { SSO_ORGANIZATION_PARAM } from "@/lib/sso-link";
import type { PublicOIDCProvider } from "@/types/api";
import { toast } from "sonner";

// Where a sign-in through an identity provider ends when it doesn't work.
const ssoErrors: Record<string, string | undefined> = {
  oidc_failed:
    "Single sign-on failed. Please try again, or contact your organization administrator.",
  oidc_expired:
    "That single sign-on attempt was already used or has expired. Start again from here.",
};

export function LoginForm() {
  const [username, setUsername] = useState("");
  const [isLoading, setIsLoading] = useState(false);
  // Why signing in without a username didn't work.
  const [passkeyNotUsed, setPasskeyNotUsed] = useState(false);
  const usernameInput = useRef<HTMLInputElement>(null);
  const { login, isWebAuthnSupported } = useAuth();
  const searchParams = useSearchParams();
  const ssoError = ssoErrors[searchParams.get("error") ?? ""];
  const requestedDestination = searchParams.get("next");
  // An organization's sign-in link names it, so nobody has to type it. After a
  // failed attempt the person stays here instead of being sent straight back.
  const linkedOrgName = searchParams.get(SSO_ORGANIZATION_PARAM)?.trim() ?? "";
  const followsLink = linkedOrgName !== "" && !searchParams.has("error");

  // Operators can close self-registration; a deployment with no users yet
  // always allows it, since that first account is how anyone gets in. The
  // footer stays absent while the answer is unknown (loading, or the endpoint
  // unreachable) rather than offering a link that may 403.
  const { data: registration } = useRegistrationPolicy();

  // SSO discovery state: hidden → org-name input → provider buttons
  const [ssoOpen, setSsoOpen] = useState(linkedOrgName !== "");
  const [ssoOrgName, setSsoOrgName] = useState(linkedOrgName);
  const [ssoLoading, setSsoLoading] = useState(false);
  const [ssoProviders, setSsoProviders] = useState<PublicOIDCProvider[]>([]);
  const [ssoOrgId, setSsoOrgId] = useState<string | null>(null);
  // Stays true until the browser leaves, so the form doesn't flash on the way.
  const [openingLink, setOpeningLink] = useState(followsLink);

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();

    if (!isWebAuthnSupported) {
      toast.error("WebAuthn is not supported in this browser");
      return;
    }

    setPasskeyNotUsed(false);
    setIsLoading(true);
    try {
      await login(username || null);
      toast.success("Login successful");
    } catch (error) {
      toast.error(errorMessage(error, "Login failed"));
    } finally {
      setIsLoading(false);
    }
  };

  const handlePasskeyLogin = async () => {
    if (!isWebAuthnSupported) {
      toast.error("WebAuthn is not supported in this browser");
      return;
    }

    setPasskeyNotUsed(false);
    setIsLoading(true);
    try {
      await login(null); // Discoverable credentials - no username needed
      toast.success("Login successful");
    } catch (error) {
      // Not every passkey can be found without the username. The browser gives
      // the same error for that as for a cancelled request.
      if (error instanceof DOMException && error.name === "NotAllowedError") {
        setPasskeyNotUsed(true);
      } else {
        toast.error(errorMessage(error, "Login failed"));
      }
    } finally {
      setIsLoading(false);
    }
  };

  // The field is disabled until the attempt is over.
  useEffect(() => {
    if (passkeyNotUsed && !isLoading) usernameInput.current?.focus();
  }, [passkeyNotUsed, isLoading]);

  /** Returns whether the browser is on its way to the identity provider. */
  const startSso = async (
    orgName: string,
    leave: (url: string) => void
  ): Promise<boolean> => {
    setSsoLoading(true);
    try {
      const result = await oidcProvidersApi.ssoLookup(orgName);
      if (!result.organizationID || result.providers.length === 0) {
        setSsoProviders([]);
        setSsoOrgId(null);
        toast.error(
          `No SSO providers are configured for "${orgName}". Check the organization name or contact your administrator.`
        );
        return false;
      }
      setSsoOrgId(result.organizationID);
      setSsoProviders(result.providers);
      if (result.providers.length === 1) {
        // Only one way to sign in — go straight to the identity provider.
        rememberPostLoginPath(
          resolvePostLoginPath(requestedDestination)
        );
        leave(
          oidcProvidersApi.authorizeUrl(
            result.organizationID,
            result.providers[0].id
          )
        );
        return true;
      }
    } catch (error) {
      toast.error(
        errorMessage(error, "SSO lookup failed")
      );
    } finally {
      setSsoLoading(false);
    }
    return false;
  };

  const handleSsoLookup = async (e: React.FormEvent) => {
    e.preventDefault();

    const orgName = ssoOrgName.trim();
    if (!orgName) {
      toast.error("Please enter your organization name");
      return;
    }
    await startSso(orgName, (url) => window.location.assign(url));
  };

  const linkOpened = useRef(false);
  useEffect(() => {
    if (!followsLink || linkOpened.current) return;
    linkOpened.current = true;
    // Replaces this page, so Back from the identity provider doesn't return to
    // the link and bounce the person forward again.
    void startSso(linkedOrgName, (url) => window.location.replace(url)).then(
      (leaving) => {
        if (!leaving) setOpeningLink(false);
      }
    );
  });

  const handleSsoContinue = (provider: PublicOIDCProvider) => {
    if (!ssoOrgId) return;
    rememberPostLoginPath(resolvePostLoginPath(requestedDestination));
    window.location.assign(oidcProvidersApi.authorizeUrl(ssoOrgId, provider.id));
  };

  if (openingLink) {
    return (
      <div
        role="status"
        className="flex items-center gap-2 text-muted-foreground"
      >
        <Loader2 className="h-4 w-4 animate-spin" />
        Opening your organization&apos;s sign-in page...
      </div>
    );
  }

  return (
    <Card className="w-full max-w-md bg-card border-border">
      <CardHeader className="space-y-1">
        <CardTitle
          role="heading"
          aria-level={1}
          className="text-2xl font-bold text-foreground"
        >
          Sign in to Strato
        </CardTitle>
        <CardDescription className="text-muted-foreground">
          Use your passkey to sign in
        </CardDescription>
      </CardHeader>
      <CardContent className="space-y-4">
        {ssoError && (
          <div
            role="alert"
            className="p-3 bg-destructive/10 border border-destructive/40 rounded-md text-sm text-destructive"
          >
            {ssoError}
          </div>
        )}

        {!isWebAuthnSupported && (
          <div className="p-3 bg-destructive/10 border border-destructive/40 rounded-md text-sm text-destructive">
            This browser doesn&apos;t support passkeys. Use one that does.
          </div>
        )}

        {/* Quick passkey login */}
        <Button
          type="button"
          className="w-full bg-primary hover:bg-primary/90"
          onClick={handlePasskeyLogin}
          disabled={isLoading || !isWebAuthnSupported}
        >
          {isLoading ? (
            <Loader2 className="h-4 w-4 animate-spin" />
          ) : (
            <KeyRound className="h-4 w-4" />
          )}
          Sign in with Passkey
        </Button>

        {passkeyNotUsed && (
          <div
            role="alert"
            className="p-3 bg-destructive/10 border border-destructive/40 rounded-md text-sm text-destructive"
          >
            <p>No passkey was used.</p>
            <p className="mt-1">
              Some passkeys only work together with your username. Enter it below
              to try again.
            </p>
          </div>
        )}

        <div className="relative">
          <div className="absolute inset-0 flex items-center">
            <span className="w-full border-t border-border" />
          </div>
          <div className="relative flex justify-center text-xs uppercase">
            <span className="bg-card px-2 text-muted-foreground">
              Or specify username
            </span>
          </div>
        </div>

        {/* Username-based login */}
        <form onSubmit={handleSubmit} className="space-y-4">
          <div className="space-y-2">
            <Label htmlFor="username" className="text-foreground">
              Username
            </Label>
            <Input
              ref={usernameInput}
              id="username"
              type="text"
              placeholder="Enter your username"
              value={username}
              onChange={(e) => setUsername(e.target.value)}
              className="bg-background border-border text-foreground placeholder:text-muted-foreground"
              disabled={isLoading}
            />
          </div>
          <Button
            type="submit"
            variant="outline"
            className="w-full border-input text-foreground hover:bg-accent"
            disabled={isLoading || !isWebAuthnSupported}
          >
            {isLoading ? (
              <Loader2 className="h-4 w-4 animate-spin" />
            ) : null}
            Sign in with Username
          </Button>
        </form>

        <div className="relative">
          <div className="absolute inset-0 flex items-center">
            <span className="w-full border-t border-border" />
          </div>
          <div className="relative flex justify-center text-xs uppercase">
            <span className="bg-card px-2 text-muted-foreground">
              Or use single sign-on
            </span>
          </div>
        </div>

        {/* SSO login */}
        {!ssoOpen ? (
          <Button
            type="button"
            variant="outline"
            className="w-full border-input text-foreground hover:bg-accent"
            onClick={() => setSsoOpen(true)}
            disabled={isLoading}
          >
            <Building2 className="h-4 w-4" />
            Sign in with SSO
          </Button>
        ) : ssoProviders.length > 0 ? (
          <div className="space-y-2">
            {ssoProviders.map((provider) => (
              <Button
                key={provider.id}
                type="button"
                variant="outline"
                className="w-full border-input text-foreground hover:bg-accent"
                onClick={() => handleSsoContinue(provider)}
              >
                <Building2 className="h-4 w-4" />
                Continue with {provider.name}
              </Button>
            ))}
            <Button
              type="button"
              variant="ghost"
              className="w-full text-muted-foreground"
              onClick={() => {
                setSsoProviders([]);
                setSsoOrgId(null);
              }}
            >
              Use a different organization
            </Button>
          </div>
        ) : (
          <form onSubmit={handleSsoLookup} className="space-y-4">
            <div className="space-y-2">
              <Label htmlFor="ssoOrganization" className="text-foreground">
                Organization
              </Label>
              <Input
                id="ssoOrganization"
                type="text"
                placeholder="Enter your organization name"
                value={ssoOrgName}
                onChange={(e) => setSsoOrgName(e.target.value)}
                className="bg-background border-border text-foreground placeholder:text-muted-foreground"
                disabled={ssoLoading}
                autoFocus
              />
            </div>
            <Button
              type="submit"
              variant="outline"
              className="w-full border-input text-foreground hover:bg-accent"
              disabled={ssoLoading}
            >
              {ssoLoading ? (
                <Loader2 className="h-4 w-4 animate-spin" />
              ) : (
                <Building2 className="h-4 w-4" />
              )}
              Continue
            </Button>
          </form>
        )}
      </CardContent>
      {registration?.selfRegistrationEnabled && (
        <CardFooter className="flex justify-center">
          <p className="text-sm text-muted-foreground">
            {registration.bootstrapRequired
              ? "No accounts exist yet. "
              : "Don't have an account? "}
            <Link href="/register" className="text-info hover:text-info">
              {registration.bootstrapRequired
                ? "Create the first one"
                : "Create one"}
            </Link>
          </p>
        </CardFooter>
      )}
    </Card>
  );
}
