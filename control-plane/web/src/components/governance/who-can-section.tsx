"use client";

import { useState, type FormEvent } from "react";
import { useMutation } from "@tanstack/react-query";
import { Info, Loader2, Search } from "lucide-react";
import { toast } from "sonner";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { Field } from "@/components/ui/field";
import { Input } from "@/components/ui/input";
import { NativeSelect } from "@/components/ui/native-select";
import { platformOperationsApi } from "@/lib/api/platform-services";
import { errorMessage } from "@/lib/errors";
import { useActionCatalog } from "@/lib/hooks";
import type { IAMNode } from "@/types/api";
import { NodePicker } from "./node-picker";
import { WhoCanResults } from "./who-can-results";

/** Answers "who can do this to that?", with the reason for each person. */
export function WhoCanSection() {
  const catalog = useActionCatalog();
  const [action, setAction] = useState("vm:read");
  const [node, setNode] = useState<IAMNode>({ type: "project", id: "" });
  const [nodeName, setNodeName] = useState<string>();

  const lookup = useMutation({
    mutationFn: async (query: {
      action: string;
      node: IAMNode;
      nodeName?: string;
    }) => ({
      answer: await platformOperationsApi.whoCan({
        action: query.action,
        node: query.node,
      }),
      nodeName: query.nodeName,
    }),
    onError: (error) => toast.error(errorMessage(error, "Lookup failed")),
  });

  const handleSubmit = (event: FormEvent) => {
    event.preventDefault();
    lookup.mutate({ action, node, nodeName });
  };

  return (
    <Card>
      <CardHeader>
        <CardTitle className="text-lg font-semibold">Who Can?</CardTitle>
        <p className="text-sm text-muted-foreground">
          Everyone who holds an action on a resource, and where that access
          comes from.
        </p>
      </CardHeader>
      <CardContent className="space-y-4">
        <form onSubmit={handleSubmit}>
          <fieldset
            disabled={lookup.isPending}
            className="grid min-w-0 items-end gap-4 md:grid-cols-[1fr_1fr_2fr_auto]"
          >
            <Field id="who-action" label="Action">
              {catalog.isError ? (
                <Input
                  id="who-action"
                  value={action}
                  onChange={(event) => setAction(event.target.value.trim())}
                  className="font-mono"
                  required
                />
              ) : (
                <NativeSelect
                  id="who-action"
                  value={action}
                  onChange={(event) => setAction(event.target.value)}
                >
                  {catalog.data ? (
                    catalog.data.map(({ service, actions }) => (
                      <optgroup key={service} label={service}>
                        {actions.map((entry) => (
                          <option key={entry.action} value={entry.action}>
                            {entry.action}
                          </option>
                        ))}
                      </optgroup>
                    ))
                  ) : (
                    <option value={action}>{action}</option>
                  )}
                </NativeSelect>
              )}
            </Field>
            <NodePicker
              node={node}
              onChange={(next, name) => {
                setNode(next);
                setNodeName(name);
              }}
            />
            <Button type="submit" disabled={!node.id}>
              {lookup.isPending ? (
                <Loader2 className="h-4 w-4 animate-spin" />
              ) : (
                <Search className="h-4 w-4" />
              )}
              Look Up
            </Button>
          </fieldset>
        </form>
        {lookup.data && <WhoCanResults {...lookup.data} />}
        {!lookup.data && !lookup.isPending && (
          <p className="flex items-center gap-2 text-sm text-muted-foreground">
            <Info className="h-4 w-4 shrink-0" />
            Pick an action and a resource to see who has access.
          </p>
        )}
      </CardContent>
    </Card>
  );
}
