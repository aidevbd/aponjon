import { imagePathFromRequest, messageBelongsToContact } from "./security.ts";

Deno.test("normalizes chat image URLs and rejects paths outside chat/", () => {
  const signedUrl = "https://files.example.test/storage/v1/object/sign/chat-images/chat/photo.webp?token=sample";
  if (imagePathFromRequest(signedUrl) !== "chat/photo.webp") {
    throw new Error("A chat image URL should normalize to its object path");
  }
  if (imagePathFromRequest("chat/../private.webp") !== null) {
    throw new Error("Path traversal must be rejected");
  }
});

Deno.test("only an unsent image message participant can read its image", () => {
  const path = "chat/photo.webp";
  const message = {
    sender_id: "contact-a",
    receiver_id: "admin-contact",
    image_url: path,
    unsent_at: null,
  };

  if (!messageBelongsToContact(message, "admin-contact", path)) {
    throw new Error("A conversation participant should be allowed");
  }
  if (messageBelongsToContact(message, "contact-b", path)) {
    throw new Error("A non-participant must be denied");
  }
  if (messageBelongsToContact({ ...message, unsent_at: "2026-01-01T00:00:00Z" }, "contact-a", path)) {
    throw new Error("Unsent images must be denied");
  }
});