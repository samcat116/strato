"use client";

import { organizationRoleLabel } from "@/lib/seeded-roles";
import { errorMessage } from "@/lib/errors";

import { useState } from "react";
import Link from "next/link";
import { usePathname } from "next/navigation";
import {
  Check,
  ChevronRight,
  CircleUser,
  LogOut,
  Monitor,
  Moon,
  Plus,
  Sun,
} from "lucide-react";
import { useTheme } from "next-themes";
import { toast } from "sonner";
import { cn } from "@/lib/utils";
import { useAuth, useOrganization } from "@/providers";
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuLabel,
  DropdownMenuRadioGroup,
  DropdownMenuRadioItem,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
} from "@/components/ui/dropdown-menu";
import { UserAvatar } from "@/components/ui/user-avatar";
import { CreateOrganizationDialog } from "./create-organization-dialog";
import { ProjectSwitcher } from "./project-switcher";
import { isNavActive, isSectionActive, navTree, type NavItem } from "./nav";
import { versionLabel, versionTitle } from "@/lib/version";

function SidebarLink({
  item,
  nested = false,
  onNavigate,
}: {
  item: NavItem;
  nested?: boolean;
  onNavigate?: () => void;
}) {
  const pathname = usePathname();
  const active = item.href ? isNavActive(pathname, item.href) : false;
  const Icon = item.icon;

  return (
    <Link
      href={item.href ?? "#"}
      onClick={onNavigate}
      className={cn(
        "flex items-center gap-2.5 rounded-[7px] py-[7px] text-[13px] transition-colors",
        nested ? "pl-[34px] pr-[9px]" : "px-[9px]",
        active
          ? "bg-accent font-semibold text-foreground"
          : "font-medium text-foreground/70 hover:bg-muted hover:text-foreground"
      )}
    >
      {!nested && <Icon className="h-4 w-4 shrink-0" strokeWidth={1.6} />}
      {item.label}
    </Link>
  );
}

/**
 * A section header with children. The header itself is not a link — it only
 * toggles the group open/closed; navigation lives entirely in the nested items.
 * The section auto-expands whenever the active route falls inside it.
 */
export function SidebarSection({
  item,
  onNavigate,
}: {
  item: NavItem;
  onNavigate?: () => void;
}) {
  const pathname = usePathname();
  const { user } = useAuth();
  const sectionActive = isSectionActive(pathname, item);
  const Icon = item.icon;

  // The section holding the current page stays expanded; a manual toggle
  // (`override`) takes precedence so other sections open/close on click.
  const [override, setOverride] = useState<{
    pathname: string;
    open: boolean;
  } | null>(null);
  // A manual choice only belongs to the route where the user made it. Once
  // navigation occurs, derive expansion from the new active section so a
  // command-palette jump never lands with its sidebar destination hidden.
  if (override && override.pathname !== pathname) {
    setOverride(null);
  }
  const open =
    override?.pathname === pathname ? override.open : sectionActive;
  const toggle = () => setOverride({ pathname, open: !open });

  const children = (item.children ?? []).filter(
    (child) => !child.adminOnly || user?.isSystemAdmin
  );

  return (
    <div>
      <button
        type="button"
        onClick={toggle}
        aria-label={open ? `Collapse ${item.label}` : `Expand ${item.label}`}
        aria-expanded={open}
        className="flex w-full items-center gap-2.5 rounded-[7px] px-[9px] py-[7px] text-[13px] font-medium text-foreground/70 transition-colors hover:bg-muted hover:text-foreground"
      >
        <Icon className="h-4 w-4 shrink-0" strokeWidth={1.6} />
        {item.label}
        <ChevronRight
          className={cn(
            "ml-auto h-3.5 w-3.5 shrink-0 transition-transform",
            open && "rotate-90"
          )}
          strokeWidth={1.6}
        />
      </button>
      {open && (
        <div className="mt-0.5 space-y-0.5">
          {children.map((child) => (
            <SidebarLink
              key={child.href ?? child.label}
              item={child}
              nested
              onNavigate={onNavigate}
            />
          ))}
        </div>
      )}
    </div>
  );
}

const themeOptions = [
  { value: "system", label: "System", icon: Monitor },
  { value: "light", label: "Light", icon: Sun },
  { value: "dark", label: "Dark", icon: Moon },
] as const;

function ThemeToggle() {
  // The dropdown content is portaled and only mounts client-side when the menu
  // opens, so reading next-themes' value here can't cause a hydration mismatch.
  // Radio items (rather than plain buttons) keep these in the menu's keyboard
  // roving-focus model so they're reachable without a mouse.
  const { theme = "system", setTheme } = useTheme();

  return (
    <DropdownMenuRadioGroup value={theme} onValueChange={setTheme}>
      {themeOptions.map(({ value, label, icon: Icon }) => (
        <DropdownMenuRadioItem key={value} value={value} className="cursor-pointer">
          <Icon className="h-4 w-4 shrink-0" strokeWidth={1.6} />
          {label}
        </DropdownMenuRadioItem>
      ))}
    </DropdownMenuRadioGroup>
  );
}

function UserCard({ onNavigate }: { onNavigate?: () => void }) {
  const { user, logout } = useAuth();
  const { currentOrg, organizations, switchOrg, refresh } = useOrganization();
  const [createOrganizationOpen, setCreateOrganizationOpen] = useState(false);

  const role = user?.isSystemAdmin
    ? "Admin"
    : organizationRoleLabel(currentOrg?.userRole);

  const handleOrganizationSwitch = async (organizationId: string) => {
    try {
      await switchOrg(organizationId);
      onNavigate?.();
    } catch (error) {
      toast.error(
        errorMessage(error, "Organization switch failed")
      );
    }
  };

  return (
    <div className="mt-1.5 border-t border-border/60 pt-1.5">
      <DropdownMenu>
        <DropdownMenuTrigger asChild>
          <button
            type="button"
            aria-label="Open user menu"
            className="flex w-full items-center gap-2.5 rounded-[7px] px-2 py-2 text-left transition-colors hover:bg-muted"
          >
            <UserAvatar email={user?.email} name={user?.displayName || user?.username} size={28} />
            <div className="min-w-0 leading-snug">
              <div className="truncate text-xs font-semibold">
                {user?.displayName || user?.username || "—"}
              </div>
              <div className="truncate text-[10.5px] capitalize text-muted-foreground">
                {role}
              </div>
            </div>
          </button>
        </DropdownMenuTrigger>
        <DropdownMenuContent align="start" className="w-56">
          <DropdownMenuLabel className="truncate text-xs font-normal text-muted-foreground">
            {user?.email}
          </DropdownMenuLabel>
          {organizations.length > 1 && (
            <>
              <DropdownMenuSeparator />
              <DropdownMenuLabel className="text-[10px] font-semibold uppercase tracking-[0.6px] text-muted-foreground">
                Organization
              </DropdownMenuLabel>
              <div className="max-h-48 overflow-y-auto">
                {organizations.map((organization) => (
                  <DropdownMenuItem
                    key={organization.id}
                    onClick={() => void handleOrganizationSwitch(organization.id)}
                    className="cursor-pointer"
                  >
                    <span className="flex-1 truncate">{organization.name}</span>
                    {currentOrg?.id === organization.id && (
                      <Check className="h-4 w-4" />
                    )}
                  </DropdownMenuItem>
                ))}
              </div>
            </>
          )}
          <DropdownMenuSeparator />
          <DropdownMenuLabel className="text-[10px] font-semibold uppercase tracking-[0.6px] text-muted-foreground">
            Theme
          </DropdownMenuLabel>
          <ThemeToggle />
          <DropdownMenuSeparator />
          <DropdownMenuItem asChild className="cursor-pointer">
            <Link href="/settings/profile" onClick={onNavigate}>
              <CircleUser className="h-4 w-4" />
              Profile &amp; passkeys
            </Link>
          </DropdownMenuItem>
          <DropdownMenuItem
            onClick={() => setCreateOrganizationOpen(true)}
            className="cursor-pointer"
          >
            <Plus className="h-4 w-4" />
            Create organization
          </DropdownMenuItem>
          <DropdownMenuSeparator />
          <DropdownMenuItem
            onClick={() => {
              void logout().catch((error) =>
                toast.error(errorMessage(error, "Sign out failed"))
              );
            }}
            className="cursor-pointer"
          >
            <LogOut className="h-4 w-4" />
            Log out
          </DropdownMenuItem>
        </DropdownMenuContent>
      </DropdownMenu>
      <CreateOrganizationDialog
        open={createOrganizationOpen}
        onOpenChange={setCreateOrganizationOpen}
        onCreated={refresh}
      />
    </div>
  );
}

export function Sidebar({
  className,
  onNavigate,
}: {
  className?: string;
  onNavigate?: () => void;
}) {
  return (
    <aside
      className={cn(
        "flex w-[236px] shrink-0 flex-col overflow-y-auto border-r border-border bg-card px-3 py-3.5",
        className
      )}
    >
      <div className="flex items-center gap-2 px-2 pb-3.5 pt-1">
        <div className="flex h-6 w-6 items-center justify-center rounded-md bg-foreground font-mono text-[13px] font-bold text-background">
          S
        </div>
        <span className="font-mono text-[15px] font-bold tracking-tight">Strato</span>
      </div>

      <div className="mb-3.5">
        <ProjectSwitcher onSelection={onNavigate} />
      </div>

      <nav className="flex flex-1 flex-col">
        <div className="space-y-0.5">
          {navTree.map((item) =>
            item.children?.length ? (
              <SidebarSection
                key={item.label}
                item={item}
                onNavigate={onNavigate}
              />
            ) : (
              <SidebarLink
                key={item.label}
                item={item}
                onNavigate={onNavigate}
              />
            )
          )}
        </div>

        <div className="flex-1" />

        <UserCard onNavigate={onNavigate} />
        <div
          title={versionTitle || undefined}
          className="px-2 pt-2 font-mono text-[10px] text-muted-foreground/70"
        >
          {versionLabel}
        </div>
      </nav>
    </aside>
  );
}
