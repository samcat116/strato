"use client";

import { Suspense, useEffect } from "react";
import { useRouter } from "next/navigation";
import { LoginForm } from "@/components/auth";
import { Button } from "@/components/ui/button";
import { useAuth } from "@/providers";
import { resolvePostLoginPath } from "@/lib/post-login-route";

export default function LoginPage() {
  const { isAuthenticated, isLoading, sessionError, refresh } = useAuth();
  const router = useRouter();

  useEffect(() => {
    if (!isLoading && isAuthenticated) {
      const requested = new URLSearchParams(window.location.search).get("next");
      router.replace(resolvePostLoginPath(requested, true));
    }
  }, [isAuthenticated, isLoading, router]);

  // Someone who is signed in is on the way out. The form must not mount for
  // them: a sign-in link would send them through the identity provider again.
  if (isLoading || isAuthenticated) {
    return (
      <div className="min-h-screen flex items-center justify-center">
        <div className="text-muted-foreground">Loading...</div>
      </div>
    );
  }

  if (sessionError) {
    return (
      <div className="min-h-screen flex flex-col items-center justify-center gap-4 p-6 text-center">
        <div>
          <h1 className="text-xl font-semibold">Unable to reach the control plane</h1>
          <p className="mt-2 text-sm text-muted-foreground">
            Session status could not be checked. Retry when the service is available.
          </p>
        </div>
        <Button onClick={() => void refresh()}>Try again</Button>
      </div>
    );
  }

  return (
    <div className="min-h-screen flex items-center justify-center p-4">
      <Suspense fallback={<div className="text-muted-foreground">Loading sign in...</div>}>
        <LoginForm />
      </Suspense>
    </div>
  );
}
