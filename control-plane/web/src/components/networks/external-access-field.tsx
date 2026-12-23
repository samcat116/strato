import { CheckboxField } from "@/components/ui/checkbox-field";

/** Whether a network's guests can reach anything outside the project. */
export function ExternalAccessField({
  checked,
  onCheckedChange,
}: {
  checked: boolean;
  onCheckedChange: (checked: boolean) => void;
}) {
  return (
    <CheckboxField
      id="networkExternalAccess"
      label="External access"
      hint="Lets guests reach the internet. When off, they reach only this project's other networks that have it off."
      checked={checked}
      onCheckedChange={onCheckedChange}
    />
  );
}
