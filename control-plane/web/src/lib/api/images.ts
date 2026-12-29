// Image API endpoints

import type { Metadata } from "@/lib/metadata";
import { api } from "./client";
import { listAllPages } from "./pagination";
import type {
  Image,
  ArtifactFetchRequest,
  ArtifactKind,
  CreateImageRequest,
  ImageUploadForm,
  UpdateImageRequest,
} from "@/types/api";

/** What describes an uploaded image. The form carries the maps as JSON. */
export type ImageUploadFields = Omit<ImageUploadForm, "file" | "name" | keyof Metadata> &
  Metadata & { name: string };

/** Posts a form through XMLHttpRequest, because fetch reports no upload progress. */
function uploadForm<T>(
  url: string,
  formData: FormData,
  onProgress?: (progress: number) => void
): Promise<T> {
  return new Promise((resolve, reject) => {
    const xhr = new XMLHttpRequest();
    xhr.open("POST", url);

    // Include credentials (cookies)
    xhr.withCredentials = true;

    xhr.upload.onprogress = (event) => {
      if (event.lengthComputable && onProgress) {
        onProgress(Math.round((event.loaded / event.total) * 100));
      }
    };

    xhr.onload = () => {
      if (xhr.status >= 200 && xhr.status < 300) {
        try {
          resolve(JSON.parse(xhr.responseText));
        } catch {
          reject(new Error("Invalid response format"));
        }
      } else {
        try {
          const error = JSON.parse(xhr.responseText);
          reject(new Error(error.reason || error.message || "Upload failed"));
        } catch {
          reject(new Error(`Upload failed with status ${xhr.status}`));
        }
      }
    };

    xhr.onerror = () => {
      reject(new Error("Network error during upload"));
    };

    xhr.send(formData);
  });
}

export const imagesApi = {
  list(projectId: string, signal?: AbortSignal): Promise<Image[]> {
    return listAllPages<Image>(`/api/projects/${projectId}/images`, {}, signal);
  },

  get(projectId: string, imageId: string, signal?: AbortSignal): Promise<Image> {
    return api.get<Image>(`/api/projects/${projectId}/images/${imageId}`, undefined, signal);
  },

  createFromURL(projectId: string, data: CreateImageRequest): Promise<Image> {
    return api.post<Image>(`/api/projects/${projectId}/images`, data);
  },

  deleteArtifact(
    projectId: string,
    imageId: string,
    kind: ArtifactKind
  ): Promise<Image> {
    return api.delete<Image>(
      `/api/projects/${projectId}/images/${imageId}/artifacts/${kind}`
    );
  },

  async upload(
    projectId: string,
    file: File,
    metadata: ImageUploadFields,
    onProgress?: (progress: number) => void
  ): Promise<Image> {
    const formData = new FormData();
    formData.append("file", file);
    formData.append("name", metadata.name);
    if (metadata.description) {
      formData.append("description", metadata.description);
    }
    if (metadata.architecture) {
      formData.append("architecture", metadata.architecture);
    }
    if (metadata.format) {
      formData.append("format", metadata.format);
    }
    if (metadata.defaultCpu) {
      formData.append("defaultCpu", metadata.defaultCpu.toString());
    }
    if (metadata.defaultMemory) {
      formData.append("defaultMemory", metadata.defaultMemory.toString());
    }
    if (metadata.defaultDisk) {
      formData.append("defaultDisk", metadata.defaultDisk.toString());
    }
    if (metadata.defaultCmdline) {
      formData.append("defaultCmdline", metadata.defaultCmdline);
    }
    if (metadata.labels) {
      formData.append("labels", JSON.stringify(metadata.labels));
    }
    if (metadata.annotations) {
      formData.append("annotations", JSON.stringify(metadata.annotations));
    }

    return uploadForm<Image>(
      `/api/projects/${projectId}/images`,
      formData,
      onProgress
    );
  },

  /** Adds a file to an image, replacing any artifact of the same kind. */
  uploadArtifact(
    projectId: string,
    imageId: string,
    kind: ArtifactKind,
    file: File,
    onProgress?: (progress: number) => void
  ): Promise<Image> {
    const formData = new FormData();
    formData.append("file", file);
    return uploadForm<Image>(
      `/api/projects/${projectId}/images/${imageId}/artifacts?kind=${encodeURIComponent(kind)}`,
      formData,
      onProgress
    );
  },

  /** Has the server download an artifact, replacing any of the same kind. */
  fetchArtifact(
    projectId: string,
    imageId: string,
    data: ArtifactFetchRequest
  ): Promise<Image> {
    return api.post<Image>(
      `/api/projects/${projectId}/images/${imageId}/artifacts/fetch`,
      data
    );
  },

  update(
    projectId: string,
    imageId: string,
    data: UpdateImageRequest
  ): Promise<Image> {
    return api.put<Image>(`/api/projects/${projectId}/images/${imageId}`, data);
  },

  delete(projectId: string, imageId: string): Promise<void> {
    return api.delete(`/api/projects/${projectId}/images/${imageId}`);
  },

  getDownloadURL(
    projectId: string,
    imageId: string,
    artifact: ArtifactKind
  ): string {
    return `/api/projects/${projectId}/images/${imageId}/download?artifact=${encodeURIComponent(artifact)}`;
  },
};
