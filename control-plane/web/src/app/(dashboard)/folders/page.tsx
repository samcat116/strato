import { redirect } from "next/navigation";

// Folders are on the Projects page. Keep this route so that existing links and
// bookmarks keep working.
export default function FoldersPage() {
  redirect("/projects");
}
