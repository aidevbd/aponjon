import { createClient } from "npm:@supabase/supabase-js@2";
import { z } from "npm:zod@3";
import { imagePathFromRequest, messageBelongsToContact } from "./security.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-chat-session",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_ROLE = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const ANON = Deno.env.get("SUPABASE_ANON_KEY")!;
const requestSchema = z.object({ path: z.string().trim().min(1).max(2048) });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });

  try {
    const rawBody = await req.json().catch(() => null);
    const parsedBody = requestSchema.safeParse(rawBody);
    if (!parsedBody.success) {
      return new Response(JSON.stringify({ error: "Invalid request" }), {
        status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }
    const path = imagePathFromRequest(parsedBody.data.path);
    if (!path) {
      return new Response(JSON.stringify({ error: "Invalid path" }), {
        status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    // Authorize and bind the requested object to this contact's own conversation.
    const admin = createClient(SUPABASE_URL, SERVICE_ROLE);
    let actorContactId: string | null = null;

    const authHeader = req.headers.get("Authorization") || "";
    if (authHeader.startsWith("Bearer ")) {
      const jwt = authHeader.slice(7);
      // Reject the anon key masquerading as a user JWT
      if (jwt !== ANON) {
        const anonClient = createClient(SUPABASE_URL, ANON);
        const { data: claims } = await anonClient.auth.getClaims(jwt);
        const sub = claims?.claims?.sub;
        if (sub) {
          const { data: contact } = await admin
            .from("contacts")
            .select("id")
            .eq("auth_user_id", sub)
            .eq("is_admin", true)
            .maybeSingle();
          if (contact) actorContactId = contact.id;
        }
      }
    }

    if (!actorContactId) {
      const sessionToken = req.headers.get("x-chat-session");
      if (sessionToken) {
        const { data } = await admin
          .from("chat_sessions")
          .select("contact_id, expires_at")
          .eq("session_token", sessionToken)
          .maybeSingle();
        if (data && new Date(data.expires_at).getTime() > Date.now()) actorContactId = data.contact_id;
      }
    }

    if (!actorContactId) {
      return new Response(JSON.stringify({ error: "Unauthorized" }), {
        status: 401, headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const { data: message, error: messageLookupError } = await admin
      .from("messages")
      .select("sender_id, receiver_id, image_url, unsent_at")
      .eq("image_url", path)
      .limit(25);

    if (messageLookupError) {
      return new Response(JSON.stringify({ error: "Unable to verify image access" }), {
        status: 500, headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }
    if (!message?.some((row) => messageBelongsToContact(row, actorContactId!, path))) {
      return new Response(JSON.stringify({ error: "Forbidden" }), {
        status: 403, headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const { data: signed, error } = await admin.storage
      .from("chat-images")
      .createSignedUrl(path, 60);

    if (error || !signed) {
      const msg = error?.message || "Sign failed";
      const isMissing = /not.?found|does not exist|object not found/i.test(msg);
      // Missing objects are expected (deleted / expired uploads); return 200 with
      // signedUrl:null so callers degrade gracefully and no error is surfaced.
      if (isMissing) {
        return new Response(JSON.stringify({ signedUrl: null, missing: true }), {
          status: 200,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }
      return new Response(JSON.stringify({ error: msg, signedUrl: null }), {
        status: 500,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }


    return new Response(JSON.stringify({ signedUrl: signed.signedUrl, path }), {
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  } catch (e) {
    return new Response(JSON.stringify({ error: (e as Error).message }), {
      status: 500, headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }
});
