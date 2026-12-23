"use client";

import Link from "next/link";
import { Folder, FolderKanban } from "lucide-react";

import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { ResourceTable } from "@/components/ui/resource-table";
import { TableCell, TableRow } from "@/components/ui/table";
import type { FolderNode } from "@/types/api";
import { folderContents } from "./folder-tree";

/** The folders and projects directly inside one folder. */
export function FolderContentsCard({ folder }: { folder: FolderNode }) {
  const entries = [
    ...folder.childOUs.map((child) => ({
      id: child.id,
      name: child.name,
      description: child.description,
      kind: "Folder",
      icon: Folder,
      href: `/folders/${child.id}`,
    })),
    ...folder.projects.map((project) => ({
      id: project.id,
      name: project.name,
      description: project.description,
      kind: "Project",
      icon: FolderKanban,
      href: `/projects/${project.id}`,
    })),
  ];
  const contents = folderContents(folder);

  return (
    <Card>
      <CardHeader>
        <CardTitle className="text-lg font-semibold">
          Contents{contents && ` (${contents})`}
        </CardTitle>
      </CardHeader>
      <CardContent>
        <ResourceTable
          columns={["Name", "Type"]}
          isLoading={false}
          isEmpty={entries.length === 0}
          emptyMessage="Nothing here that you can see. Create a project or move one here from the Projects page."
          hasActions={false}
        >
          {entries.map(({ icon: Icon, ...entry }) => (
            <TableRow key={entry.id}>
              <TableCell>
                <div className="flex items-start gap-2">
                  <Icon
                    aria-hidden="true"
                    className="mt-0.5 size-4 shrink-0 text-muted-foreground"
                  />
                  <div>
                    <Link
                      href={entry.href}
                      className="font-medium text-foreground hover:text-info hover:underline"
                    >
                      {entry.name}
                    </Link>
                    {entry.description && (
                      <div className="text-sm text-muted-foreground">
                        {entry.description}
                      </div>
                    )}
                  </div>
                </div>
              </TableCell>
              <TableCell className="text-muted-foreground">
                {entry.kind}
              </TableCell>
            </TableRow>
          ))}
        </ResourceTable>
      </CardContent>
    </Card>
  );
}
