/**
 * Edge Function: auth-email-hook
 * 
 * Supabase Auth email hook for sending custom magic link emails.
 * Validates email domain against BU settings before sending.
 * 
 * @module auth
 * @version 1.0.0
 * 
 * ## Features
 * - Receives auth email events from Supabase Auth
 * - Validates email domain against bu_units.allowed_email_domains
 * - Builds custom magic link email with Hub branding
 * - Sends via SendGrid (with Resend fallback)
 * 
 * ## Authentication
 * - verify_jwt: false (called by Supabase Auth system)
 * - Uses SUPABASE_SERVICE_ROLE_KEY for domain validation
 * 
 * ## Request
 * - Method: POST
 * - Body: {@link AuthEmailPayload} from Supabase Auth
 * 
 * ## Response
 * - Success: { success: true, provider: string }
 * - Error: { error: { http_code: number, message: string } }
 * 
 * ## Notes
 * - This is a Supabase Auth Hook, not called directly by frontend
 * - Domain validation prevents unauthorized email domains
 * - Magic link URL construction uses Supabase verify endpoint
 */
import { serve } from "https://deno.land/std@0.190.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.39.3";
import { sendEmail, buildMagicLinkEmailHtml, formatEmailDateTime } from "../_shared/email-sender.ts";
import { NO_REPLY_EMAIL } from "../_shared/constants.ts";
import { corsHeaders } from "../_shared/middleware.ts";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SUPABASE_SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const AUTH_HOOK_SECRET = Deno.env.get("SEND_EMAIL_HOOK_SECRET") || Deno.env.get("AUTH_HOOK_SECRET") || "";

function isAllowedRedirectUrl(candidate: string | undefined): boolean {
  if (!candidate) return false;
  try {
    const url = new URL(candidate);
    const host = url.hostname.toLowerCase();
    if (url.protocol === "https:") {
      return (
        host === "jetimob.com" ||
        host.endsWith(".jetimob.com") ||
        host === "next-jetimob.lovable.app" ||
        /^id-preview--[a-z0-9-]+\.lovable\.app$/.test(host)
      );
    }
    return url.protocol === "http:" && (host === "localhost" || host === "127.0.0.1");
  } catch {
    return false;
  }
}

async function verifyHookRequest(req: Request, rawBody: string): Promise<boolean> {
  // 1. Accept internal service role bearer token
  const authHeader = req.headers.get("Authorization") ?? "";
  const bearer = authHeader.startsWith("Bearer ") ? authHeader.slice(7).trim() : "";
  if (bearer && bearer === SUPABASE_SERVICE_ROLE_KEY) {
    return true;
  }

  // 2. Accept Standard Webhooks HMAC-SHA256 signature from Supabase Auth Hook
  if (!AUTH_HOOK_SECRET) return false;
  const webhookId = req.headers.get("webhook-id");
  const webhookTimestamp = req.headers.get("webhook-timestamp");
  const webhookSignature = req.headers.get("webhook-signature");
  if (!webhookId || !webhookTimestamp || !webhookSignature) return false;

  const secretBase64 = AUTH_HOOK_SECRET.replace(/^v1,whsec_/, "").replace(/^whsec_/, "");
  const secretBytes = Uint8Array.from(atob(secretBase64), (c) => c.charCodeAt(0));
  const key = await crypto.subtle.importKey(
    "raw",
    secretBytes,
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"]
  );
  const signedContent = `${webhookId}.${webhookTimestamp}.${rawBody}`;
  const mac = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(signedContent));
  const expectedSig = btoa(String.fromCharCode(...new Uint8Array(mac)));

  const signatures = webhookSignature.split(" ").map((s) => s.replace(/^v1,/, ""));
  return signatures.includes(expectedSig);
}

interface AuthEmailPayload {
  user: {
    email: string;
    user_metadata?: {
      first_name?: string;
      display_name?: string;
    };
  };
  email_data: {
    token: string;
    token_hash: string;
    redirect_to: string;
    email_action_type: string;
    site_url: string;
  };
}

// Check if email domain is allowed in any active BU
async function isEmailDomainAllowed(email: string): Promise<{ allowed: boolean; buName: string | null }> {
  const supabase = createClient(SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY);
  
  const domain = email.split("@")[1]?.toLowerCase();
  if (!domain) {
    return { allowed: false, buName: null };
  }

  const { data, error } = await supabase
    .from("bu_units")
    .select("id, name, allowed_email_domains")
    .eq("status", "active");

  if (error) {
    console.error("Error checking email domain:", error);
    return { allowed: false, buName: null };
  }

  // Check if domain exists in any BU's allowed_email_domains
  for (const bu of data || []) {
    const allowedDomains = bu.allowed_email_domains || [];
    if (allowedDomains.some((d: string) => d.toLowerCase() === domain)) {
      return { allowed: true, buName: bu.name };
    }
  }

  // Fallback: external users (partner_contacts) — domain isn't in any BU,
  // but email is explicitly registered as an active partner contact.
  // Resolves the BU via the first active association so the email keeps the
  // BU branding, and unblocks first-time magic links for renamed/new external emails.
  const { data: contact } = await supabase
    .from("partner_contacts")
    .select("id, partner_contact_bu_associations!inner(bu_id, is_active, bu_units!inner(name, status))")
    .ilike("email", email)
    .eq("status", "active")
    .is("deleted_at", null)
    .eq("partner_contact_bu_associations.is_active", true)
    .is("partner_contact_bu_associations.deleted_at", null)
    .eq("partner_contact_bu_associations.bu_units.status", "active")
    .limit(1)
    .maybeSingle();

  if (contact) {
    const assoc = (contact as any).partner_contact_bu_associations?.[0];
    const buName = assoc?.bu_units?.name ?? null;
    return { allowed: true, buName };
  }

  return { allowed: false, buName: null };
}

const handler = async (req: Request): Promise<Response> => {
  // Handle CORS preflight requests
  if (req.method === "OPTIONS") {
    return new Response(null, { headers: corsHeaders });
  }

  try {
    const rawBody = await req.text();
    const verified = await verifyHookRequest(req, rawBody);
    if (!verified) {
      return new Response(
        JSON.stringify({ error: { http_code: 401, message: "Unauthorized" } }),
        { status: 401, headers: { "Content-Type": "application/json", ...corsHeaders } }
      );
    }

    const payload: AuthEmailPayload = JSON.parse(rawBody);
    const domainForLog = payload.user?.email?.split("@")[1]?.toLowerCase() || "unknown";
    console.log("Received auth email hook payload for domain:", domainForLog);

    // Guard: Validate payload structure before destructuring
    if (!payload.user?.email || !payload.email_data?.token_hash) {
      console.warn("Invalid payload received - missing user.email or email_data.token_hash");
      return new Response(
        JSON.stringify({ 
          error: {
            http_code: 400,
            message: "Invalid payload: missing required fields" 
          }
        }),
        {
          status: 400,
          headers: { "Content-Type": "application/json", ...corsHeaders },
        }
      );
    }

    const { user, email_data } = payload;
    const { token_hash, redirect_to, email_action_type } = email_data;

    if (!isAllowedRedirectUrl(redirect_to)) {
      return new Response(
        JSON.stringify({ error: { http_code: 400, message: "Invalid redirect_to origin" } }),
        { status: 400, headers: { "Content-Type": "application/json", ...corsHeaders } }
      );
    }

    // Validate email domain against BU allowed domains
    const { allowed, buName } = await isEmailDomainAllowed(user.email);
    
    if (!allowed) {
      const domain = user.email.split('@')[1] || 'unknown';
      console.warn("Auth hook called with unauthorized email domain:", domain);
      return new Response(
        JSON.stringify({ 
          error: {
            http_code: 403,
            message: `O domínio @${domain} não está autorizado para acesso ao Next.` 
          }
        }),
        {
          status: 403,
          headers: { "Content-Type": "application/json", ...corsHeaders },
        }
      );
    }

    // Construct the magic link URL
    const magicLink = `${SUPABASE_URL}/auth/v1/verify?token=${token_hash}&type=${email_action_type}&redirect_to=${encodeURIComponent(redirect_to)}`;

    console.log("Constructed magic link for domain:", domainForLog, "BU:", buName);

    // Get display name - always use first name only for greetings
    const fullName = user.user_metadata?.first_name || 
                     user.user_metadata?.display_name || 
                     user.email.split('@')[0];
    const displayName = fullName.split(' ')[0]; // Use first name only

    // Build email HTML
    const html = buildMagicLinkEmailHtml({
      magicLink,
      displayName,
      buName: buName || undefined,
    });

    // Send email via SendGrid (with Resend fallback)
    const result = await sendEmail({
      to: user.email,
      subject: `Seu link de acesso ao Next ${buName || "Jet"} - ${formatEmailDateTime()}`,
      html,
      from: {
        email: NO_REPLY_EMAIL,
        name: `Next ${buName || "Jet"}`,
      },
    });

    if (!result.success) {
      console.error("Failed to send email:", result.error);
      return new Response(
        JSON.stringify({ 
          error: {
            http_code: 500,
            message: result.error || "Erro ao enviar email." 
          }
        }),
        {
          status: 500,
          headers: { "Content-Type": "application/json", ...corsHeaders },
        }
      );
    }

    console.log(`Email sent successfully via ${result.provider} for domain: ${domainForLog}`);

    return new Response(JSON.stringify({ success: true, provider: result.provider }), {
      status: 200,
      headers: { "Content-Type": "application/json", ...corsHeaders },
    });
  } catch (error) {
    console.error("Error in auth-email-hook function:", error);
    const message = error instanceof Error ? error.message : String(error);
    return new Response(
      JSON.stringify({ 
        error: {
          http_code: 500,
          message,
        }
      }),
      {
        status: 500,
        headers: { "Content-Type": "application/json", ...corsHeaders },
      }
    );
  }
};

serve(handler);
