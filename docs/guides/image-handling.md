---
publish: true
eleventyNavigation:
  key: Image handling
  parent: "Guides: Frontend"
  order: 3
---

# Image handling

Recipe images are published as PNGs with thumbnails and grouped into ordered collections. This guide defines their processing, identity, metadata, deletion and caching contracts.

Normal client data operations go through GraphQL via trusted ingress. The REST contracts below describe internal backend operations, not direct client access. Public image delivery under `/public/` is the intentional exception.

## Contents

- [Uploads and cropping](#uploads-and-cropping)
  - [Published images](#published-images)
  - [Explicit crops](#explicit-crops)
  - [Upload failures](#upload-failures)
- [Image collections](#image-collections)
  - [Identity and ordering](#identity-and-ordering)
  - [Metadata](#metadata)
- [Deletion and retention](#deletion-and-retention)
- [Public delivery and caching](#public-delivery-and-caching)
- [Related documents](#related-documents)

## Uploads and cropping

`POST /images/:recipeId` accepts a raw image body with `Content-Type: image/jpeg`, `image/jpg` or `image/png`. The declared type must match the image data. A successful upload returns `201` with the published image's metadata as JSON.

### Published images

EXIF orientation is applied before cropping. The selected source region produces a 648x486 normal image and a 300x225 thumbnail, each resized independently. Both outputs are PNGs, preserving transparency; the original upload is not retained.

When no crop is supplied, a centered automatic crop is used, including for small source images.

### Explicit crops

The query parameters `cropX`, `cropY`, `cropWidth` and `cropHeight` must be supplied together, once each, as nonnegative decimal integers. Coordinates refer to the source image after EXIF orientation.

The crop must:

- have positive width and height;
- fit within the oriented source image;
- have an exact 4:3 aspect ratio; and
- cover at least 300x225 source pixels.

Invalid explicit crops return `400`; they never fall back to automatic cropping. The codes are `invalid-crop`, `invalid-crop-aspect-ratio`, `crop-out-of-bounds` and `crop-too-small`. Parameter parsing failures identify the offending or missing `queryParameter` in `errors`.

### Upload failures

Unsupported or mismatching types, undecodable images and excessive pixel counts return `400`. Excessive encoded upload bytes return `413`. The upload and pixel limits are configured by the [images service](../../images/README.md#configuration).

A new eleventh collection image returns `409 image-limit-reached`. Storage failures return `500`. Error response structure and GraphQL forwarding follow [API errors](api-errors.md).

## Image collections

### Identity and ordering

Each recipe retains at most ten collection entries. An image's `id` is the lowercase SHA-256 digest of its normal PNG output.

Uploads place the image first, making it the default, and deduplicate by this identity. Re-uploading identical normal output keeps the same identity and may update its thumbnail and publication metadata. Other entries remain in order. An empty collection has no default.

`PUT /images/:recipeId/order` accepts an `application/json` array containing every current image ID exactly once. It returns `200` with the reordered metadata array. Reordering changes the default without changing image URLs or publication metadata. Invalid orders return `400 invalid-image-order`; a non-JSON content type returns `415`.

Image URLs and metadata remain available across service restarts.

### Metadata

`GET /images/:recipeId/meta` returns the ordered metadata array, or `[]` for a recipe with no images. `GET /images/:recipeId/meta/0` returns the default entry, or `404 image-not-found` when the collection is empty. Both routes accept a trailing slash.

Each entry contains:

| Field             | Meaning                            |
| ----------------- | ---------------------------------- |
| `recipeId`        | Recipe identifier.                 |
| `id`              | Normal image's content identity.   |
| `width`, `height` | Normal image dimensions in pixels. |
| `size`            | Normal PNG size in bytes.          |
| `modified`        | Last successful publication time.  |
| `url`             | Public normal-image URL.           |
| `thumbUrl`        | Public thumbnail URL.              |

Previously stored 650x488 normal images remain readable. Metadata failures or missing/corrupt image outputs return `500`, not a misleading empty collection. The default route checks only the default image's outputs.

Successful metadata responses use `Cache-Control: no-store`.

## Deletion and retention

`DELETE /images/:recipeId/:imageId` removes an entry from the collection and returns `204`. It accepts a trailing slash. An absent image returns `404 image-not-found`; a malformed image ID returns `400 invalid-image-id`.

Removing a collection entry does not immediately remove its published files. Unreferenced files are removed later by backup-mode compaction; see [production backup cleanup](../production-kubernetes.md#backup-cleanup). Retained image versions consume disk space until deletion or compaction.

`DELETE /images/:recipeId` deletes every retained and orphaned image output for exactly that recipe. It returns `204`, or `404` when no image data exists.

`DELETE /images` and `DELETE /images/` delete all service-owned image data only with explicit `MODE=testing`. They are not available in production, including when `MODE` is unset, or in backup mode, and must not be exposed through public ingress, GraphQL or MCP.

Deletion cannot revoke copies already cached by browsers or CDNs.

## Public delivery and caching

Only hash-named PNGs are served under `/public/`:

- Normal images: `<recipe-id>-<64 lowercase hex hash>.png`.
- Thumbnails: `<recipe-id>-<64 lowercase hex hash>-thumb.png`.

Each filename contains the SHA-256 digest of that output's bytes; the thumbnail's hash is independent of the normal image's identity.

Successful responses and conditional `304` responses use `Cache-Control: public, max-age=31536000, immutable` and a content-hash ETag. Error responses do not use these public cache headers.

## Related documents

- [`images` project](../../images/README.md)
- [API errors](api-errors.md)
- [Production Kubernetes operations](../production-kubernetes.md)
- [Project overview](../projects.md)
