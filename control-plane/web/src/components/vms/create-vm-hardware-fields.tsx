"use client";

import type { Dispatch, SetStateAction } from "react";
import { CheckboxField } from "@/components/ui/checkbox-field";
import { WithInfo } from "@/components/ui/info-tip";

interface VMHardwareFieldsProps {
  isLoading: boolean;
  /** Secure Boot, TPM and the graphics console all need QEMU. */
  isQEMU: boolean;
  secureBoot: boolean;
  setSecureBoot: Dispatch<SetStateAction<boolean>>;
  tpm: boolean;
  setTpm: Dispatch<SetStateAction<boolean>>;
  graphicsConsole: boolean;
  setGraphicsConsole: Dispatch<SetStateAction<boolean>>;
}

/** Optional virtual hardware, fixed or costly enough to ask for at creation. */
export function VMHardwareFields({
  isLoading,
  isQEMU,
  secureBoot,
  setSecureBoot,
  tpm,
  setTpm,
  graphicsConsole,
  setGraphicsConsole,
}: VMHardwareFieldsProps) {
  return (
    <div className="space-y-3 rounded-md border border-border p-3">
      <div className="space-y-1">
        <WithInfo
          label="Virtual hardware"
          info="Windows 11 and Server 2025 need both Secure Boot and TPM 2.0. Linux guests can leave these off."
        >
          <p className="text-sm font-medium">Virtual hardware</p>
        </WithInfo>
        {!isQEMU && (
          <p className="text-xs text-muted-foreground">
            Available only with QEMU.
          </p>
        )}
      </div>
      <div className="grid gap-4 sm:grid-cols-3">
        <CheckboxField
          id="secureBoot"
          label="Secure Boot"
          info="Boots signed firmware with Microsoft's keys enrolled."
          checked={isQEMU && secureBoot}
          onCheckedChange={setSecureBoot}
          disabled={isLoading || !isQEMU}
        />
        <CheckboxField
          id="tpm"
          label="TPM 2.0"
          info={
            <>
              Emulated per VM. Runs only on nodes with <code>swtpm</code>{" "}
              installed.
            </>
          }
          checked={isQEMU && tpm}
          onCheckedChange={setTpm}
          disabled={isLoading || !isQEMU}
        />
        <CheckboxField
          id="graphicsConsole"
          label="Graphics console"
          hint="Can't be changed later."
          info="A virtual display over VNC, for graphical installers or a guest with no network."
          checked={isQEMU && graphicsConsole}
          onCheckedChange={setGraphicsConsole}
          disabled={isLoading || !isQEMU}
        />
      </div>
    </div>
  );
}
