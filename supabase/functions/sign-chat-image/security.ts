export function imagePathFromRequest(input: string): string | null {
  let path = input.trim();
  const match = path.match(/\/chat-images\/(.+)$/);

  if (match) {
    try {
      path = decodeURIComponent(match[1].split("?")[0]);
    } catch {
      return null;
    }
  }

  return /^chat\/[A-Za-z0-9_.-]+$/.test(path) ? path : null;
}

type ChatImageMessage = {
  sender_id: string;
  receiver_id: string;
  image_url: string | null;
  unsent_at: string | null;
};

export function messageBelongsToContact(
  message: ChatImageMessage,
  contactId: string,
  path: string,
): boolean {
  return message.image_url === path
    && message.unsent_at === null
    && (message.sender_id === contactId || message.receiver_id === contactId);
}