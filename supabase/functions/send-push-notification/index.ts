import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { checkCaller } from "../_shared/caller.ts";
import { SignJWT, importPKCS8 } from "https://deno.land/x/jose@v5.2.3/index.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type, x-supabase-client-platform, x-supabase-client-platform-version, x-supabase-client-runtime, x-supabase-client-runtime-version",
};

type ServiceAccount = {
  client_email: string;
  private_key: string;
  project_id: string;
};

async function getFcmAccessToken(sa: ServiceAccount): Promise<string> {
  const key = await importPKCS8(sa.private_key, "RS256");
  const jwt = await new SignJWT({
    scope: "https://www.googleapis.com/auth/firebase.messaging",
  })
    .setProtectedHeader({ alg: "RS256", typ: "JWT" })
    .setIssuer(sa.client_email)
    .setSubject(sa.client_email)
    .setAudience("https://oauth2.googleapis.com/token")
    .setIssuedAt()
    .setExpirationTime("1h")
    .sign(key);

  const res = await fetch("https://oauth2.googleapis.com/token", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({
      grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
      assertion: jwt,
    }),
  });
  const json = await res.json();
  if (!json.access_token) {
    throw new Error(`FCM auth failed: ${JSON.stringify(json)}`);
  }
  return json.access_token as string;
}

/** Web notifications need full https addresses for their link and icon. */
const SITE_URL = (Deno.env.get("PUBLIC_SITE_URL")?.trim() || "https://kutumbika.brandzaha.in").replace(/\/+$/, "");

/** Visitor-at-gate approvals ring loudly on phones (Android channel + bundled sound). */
const VISITOR_KIND = "visitor_approval";

async function sendFcmToToken(
  accessToken: string,
  projectId: string,
  deviceToken: string,
  title: string,
  body: string,
  imageUrl?: string,
  dataPayload?: Record<string, string>,
  kind?: string,
): Promise<{ ok: boolean; status: number; body: string }> {
  const data: Record<string, string> = {
    ...(dataPayload ?? {}),
  };
  const visitor = kind === VISITOR_KIND;
  const message: Record<string, unknown> = {
    token: deviceToken,
    notification: { title, body },
    data,
    // Native apps (Flutter): deliver immediately, even in Doze; visitor approvals use the
    // "Visitor at gate" channel with the doorbell sound and expire with the 2-minute wait.
    android: {
      priority: "HIGH",
      ...(visitor ? { ttl: "120s" } : {}),
      notification: {
        channel_id: visitor ? "visitor_approvals" : "kutumbika_alerts",
        sound: visitor ? "visitor_bell" : "default",
        notification_priority: visitor ? "PRIORITY_MAX" : "PRIORITY_HIGH",
        visibility: "PUBLIC",
        default_vibrate_timings: true,
      },
    },
    apns: {
      headers: { "apns-priority": "10" },
      payload: { aps: { sound: visitor ? "visitor_bell.caf" : "default" } },
    },
  };
  // Browsers show this themselves (public/firebase-messaging-sw.js does not show it a second time).
  message.webpush = {
    notification: {
      title,
      body,
      icon: `${SITE_URL}/icons/icon-192.png`,
      vibrate: [180, 80, 180],
      ...(imageUrl ? { image: imageUrl } : {}),
    },
    fcm_options: { link: `${SITE_URL}/` },
  };

  const res = await fetch(
    `https://fcm.googleapis.com/v1/projects/${projectId}/messages:send`,
    {
      method: "POST",
      headers: {
        Authorization: `Bearer ${accessToken}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({ message }),
    },
  );
  const text = await res.text();
  return { ok: res.ok, status: res.status, body: text };
}

serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }

  try {
    const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
    const SUPABASE_SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
    const supabase = createClient(SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY);

    const body = await req.json();
    const caller = await checkCaller(req, supabase, SUPABASE_SERVICE_ROLE_KEY, body, ["admin", "guard"]);
    if (caller instanceof Response) return caller;

    const {
      title,
      message,
      target_type,
      target_ids,
      target_flat_numbers,
      target_tokens,
      media_items,
      society_id,
      sound_key,
      sound_custom_url,
      kind,
      data: extraData,
    } = body;

    if (!title || !message) {
      return new Response(JSON.stringify({ error: "Title and message required" }), {
        status: 400,
        headers: { ...corsHeaders, "Content-Type": "application/json" },
      });
    }

    const fcmJson = Deno.env.get("FIREBASE_SERVICE_ACCOUNT_JSON");
    if (fcmJson) {
      let sa: ServiceAccount;
      try {
        sa = JSON.parse(fcmJson) as ServiceAccount;
      } catch {
        return new Response(JSON.stringify({ error: "Invalid FIREBASE_SERVICE_ACCOUNT_JSON" }), {
          status: 500,
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      let tokens: string[] = [];
      if (Array.isArray(target_tokens) && target_tokens.length > 0) {
        tokens = [...new Set(target_tokens.filter(Boolean))];
      } else {
        let tokenQuery = supabase.from("fcm_web_tokens").select("token");

        if (society_id) {
          tokenQuery = tokenQuery.eq("society_id", society_id);
        }

        if (target_type === "flat" && Array.isArray(target_flat_numbers) && target_flat_numbers.length > 0) {
          tokenQuery = tokenQuery.in("flat_number", target_flat_numbers);
        } else if (target_type === "user" && Array.isArray(target_ids) && target_ids.length > 0) {
          tokenQuery = tokenQuery.in("app_user_id", target_ids);
        }

        const { data: tokenRows, error: tErr } = await tokenQuery;
        if (tErr) {
          return new Response(JSON.stringify({ error: tErr.message }), {
            status: 500,
            headers: { ...corsHeaders, "Content-Type": "application/json" },
          });
        }
        tokens = [...new Set((tokenRows ?? []).map((r: { token: string }) => r.token).filter(Boolean))];
      }
      if (tokens.length === 0) {
        return new Response(JSON.stringify({ success: true, channel: "fcm", sent: 0, note: "no_tokens" }), {
          headers: { ...corsHeaders, "Content-Type": "application/json" },
        });
      }

      const accessToken = await getFcmAccessToken(sa);
      let sk = typeof sound_key === "string" && sound_key ? String(sound_key) : "digital";
      let scu = typeof sound_custom_url === "string" ? String(sound_custom_url) : "";
      if (society_id) {
        const { data: soc } = await supabase
          .from("societies")
          .select("admin_push_sound_url")
          .eq("id", society_id)
          .maybeSingle();
        const societyUrl = typeof soc?.admin_push_sound_url === "string" ? soc.admin_push_sound_url.trim() : "";
        if (societyUrl) {
          sk = "custom";
          scu = societyUrl;
        }
      }
      const fcmData: Record<string, string> = {
        sound_key: sk,
        sound_custom_url: scu,
      };
      if (typeof kind === "string" && kind) fcmData.kind = kind;
      if (extraData && typeof extraData === "object") {
        for (const [k, v] of Object.entries(extraData as Record<string, unknown>)) {
          if (v !== null && v !== undefined) fcmData[k] = String(v);
        }
      }
      const firstImage = Array.isArray(media_items)
        ? media_items.find((m: { kind?: string; url?: string }) => m?.kind === "image" && m?.url)
        : undefined;
      const firstVideo = Array.isArray(media_items)
        ? media_items.find((m: { kind?: string; url?: string }) => m?.kind === "video" && m?.url)
        : undefined;
      const imageUrl = (firstImage?.url || firstVideo?.url) as string | undefined;

      let sent = 0;
      const errors: string[] = [];
      for (const tok of tokens) {
        const r = await sendFcmToToken(
          accessToken,
          sa.project_id,
          tok,
          title,
          message,
          imageUrl,
          fcmData,
          typeof kind === "string" ? kind : undefined,
        );
        if (r.ok) sent++;
        else if (r.status === 404 || r.body.includes("NOT_FOUND") || r.body.includes("registration-token")) {
          await supabase.from("fcm_web_tokens").delete().eq("token", tok);
        } else {
          errors.push(r.body.slice(0, 200));
        }
      }

      return new Response(
        JSON.stringify({
          success: true,
          channel: "fcm",
          sent,
          attempted: tokens.length,
          errors: errors.slice(0, 3),
        }),
        { headers: { ...corsHeaders, "Content-Type": "application/json" } },
      );
    }

    return new Response(JSON.stringify({ error: "Configure FIREBASE_SERVICE_ACCOUNT_JSON for push" }), {
      status: 500,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  } catch (err) {
    return new Response(JSON.stringify({ error: String(err) }), {
      status: 500,
      headers: { ...corsHeaders, "Content-Type": "application/json" },
    });
  }
});
