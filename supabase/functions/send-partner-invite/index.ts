/**
 * send-partner-invite
 * 
 * Sends an invitation email to a newly created partner contact.
 * Uses the notification template system (partner.invite) for customization.
 * 
 * Uses centralized error handling via _shared/error-handler.ts
 */
import { serve } from "https://deno.land/std@0.190.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.39.3";
import { sendEmail } from "../_shared/email-sender.ts";
import { NO_REPLY_EMAIL, SITE_URL } from "../_shared/constants.ts";
import { 
  withErrorHandling, 
  createErrorResponse,
  validateRequiredFields,
  validateUUID,
} from "../_shared/error-handler.ts";
import { corsHeaders } from "../_shared/middleware.ts";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SUPABASE_SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!

interface PartnerInviteRequest {
  contact_id: string;
  bu_id: string;
}

interface TemplateResolution {
  template_id: string;
  version_id: string;
  subject: string | null;
  body: string;
  variables_used: string[];
  is_bu_override: boolean;
}

function escapeHtml(value: string): string {
  return value
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

function renderTemplate(
  template: string,
  variables: Record<string, unknown>,
  options: { escapeValues?: boolean } = {}
): string {
  let result = template;
  for (const [key, value] of Object.entries(variables)) {
    const placeholder = `{{${key}}}`;
    const raw = String(value ?? "");
    const rendered = options.escapeValues ? escapeHtml(raw) : raw;
    result = result.split(placeholder).join(rendered);
  }
  // Remove any unresolved placeholders
  result = result.replace(/\{\{\w+\}\}/g, "");
  return result;
}

const handler = withErrorHandling(async (req: Request, requestId: string): Promise<Response> => {
  // Validate JWT
  const authHeader = req.headers.get("Authorization");
  if (!authHeader) {
    return createErrorResponse("UNAUTHORIZED", requestId, {
      message: "Missing authorization header",
    });
  }

  const supabase = createClient(SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY);

  // Validate the user's JWT
  const token = authHeader.replace("Bearer ", "");
  const { data: { user }, error: authError } = await supabase.auth.getUser(token);
  
  if (authError || !user) {
    return createErrorResponse("INVALID_TOKEN", requestId);
  }

  const body = await req.json() as PartnerInviteRequest;
  const { contact_id, bu_id } = body;

  // Validate required fields
  const validationError = validateRequiredFields(
    { contact_id, bu_id }, 
    ['contact_id', 'bu_id'], 
    requestId
  );
  if (validationError) return validationError;

  // Validate UUIDs
  const contactIdError = validateUUID(contact_id, 'contact_id', requestId);
  if (contactIdError) return contactIdError;
  
  const buIdError = validateUUID(bu_id, 'bu_id', requestId);
  if (buIdError) return buIdError;

  // Authorize caller: must be platform admin, BU admin, or have partner management permission in target BU
  const [{ data: isPlatformAdmin }, { data: isBuAdmin }, { data: callerProfile }] = await Promise.all([
    supabase.rpc("is_platform_admin", { _user_id: user.id }),
    supabase.rpc("is_bu_admin", { p_user_id: user.id, p_bu_id: bu_id }),
    supabase.from("profiles").select("id").eq("user_id", user.id).maybeSingle(),
  ]);

  let canInvite = Boolean(isPlatformAdmin) || Boolean(isBuAdmin);
  if (!canInvite && callerProfile?.id) {
    const { data: hasPartnerPerm } = await supabase.rpc("has_permission", {
      p_user_id: callerProfile.id,
      p_bu_id: bu_id,
      p_permission_key: "tickets.partners.manage:bu",
    });
    canInvite = Boolean(hasPartnerPerm);
  }
  if (!canInvite) {
    return createErrorResponse("FORBIDDEN", requestId, {
      message: "Sem permissão para convidar contatos parceiros nesta unidade de negócio",
    });
  }

  console.log(`[${requestId}] Processing invite for contact ${contact_id} in BU ${bu_id}`);

  // Fetch contact details (global contact model)
  const { data: contact, error: contactError } = await supabase
    .from("partner_contacts")
    .select(`
      id,
      name,
      email,
      bu_id,
      external_company:external_companies(id, name)
    `)
    .eq("id", contact_id)
    .is("deleted_at", null)
    .single();

  if (contactError || !contact) {
    console.error(`[${requestId}] Contact not found:`, contactError);
    return createErrorResponse("NOT_FOUND", requestId, {
      message: "Contato não encontrado",
    });
  }

  // Strictly verify contact has an active association with the specified BU
  const { data: assoc, error: assocError } = await supabase
    .from("partner_contact_bu_associations")
    .select("id, is_active")
    .eq("partner_contact_id", contact_id)
    .eq("bu_id", bu_id)
    .is("deleted_at", null)
    .maybeSingle();

  const hasValidAssociation = Boolean(assoc && assoc.is_active) || contact.bu_id === bu_id;
  if (assocError || !hasValidAssociation) {
    console.warn(`[${requestId}] Contact ${contact_id} is not actively associated with BU ${bu_id}`);
    return createErrorResponse("FORBIDDEN", requestId, {
      message: "Contato não está associado ativamente a esta unidade de negócio",
    });
  }

  // Fetch BU details separately
  const { data: buData } = await supabase
    .from("bu_units")
    .select("id, name")
    .eq("id", bu_id)
    .single();

  const contactData = contact as { name: string; email: string; external_company?: { name?: string } | null };
  const buName = buData?.name || "Next";
  const companyName = contactData.external_company?.name || "Empresa Parceira";

  // Fetch inviter profile
  const { data: inviterProfile } = await supabase
    .from("profiles")
    .select("first_name, last_name")
    .eq("user_id", user.id)
    .single();

  const inviterName = inviterProfile 
    ? `${inviterProfile.first_name || ""} ${inviterProfile.last_name || ""}`.trim() || "Equipe"
    : "Equipe";

  // Get the template (with BU override support)
  const { data: templateData, error: templateError } = await supabase
    .rpc("resolve_notification_template", {
      p_event_slug: "partner.invite",
      p_channel: "email",
      p_bu_id: bu_id,
    });

  let subject = "Você foi convidado para acessar o Next";
  let body_html = "";

  // Build base URL for access (public app URL, never the backend URL)
  const accessUrl = `${SITE_URL.replace(/\/+$/, "")}/auth?email=${encodeURIComponent(contactData.email ?? "")}`;

  if (templateError || !templateData || templateData.length === 0) {
    console.warn(`[${requestId}] No template found, using fallback`);
    
    subject = `Você foi convidado para acessar o Next ${buName}`;
    body_html = `
      <!DOCTYPE html>
      <html>
      <head><meta charset="utf-8"></head>
      <body style="font-family: sans-serif; padding: 20px;">
        <h2>Olá, ${escapeHtml(contactData.name)}!</h2>
        <p>Você foi convidado(a) por <strong>${escapeHtml(inviterName)}</strong> para acessar o Next como parceiro externo da empresa <strong>${escapeHtml(companyName)}</strong>.</p>
        <p>Acesse: <a href="${escapeHtml(accessUrl)}">${escapeHtml(accessUrl)}</a></p>
        <p>Use o e-mail <strong>${escapeHtml(contactData.email)}</strong> para fazer login.</p>
      </body>
      </html>
    `;
  } else {
    const template = templateData[0] as TemplateResolution;
    
    const variables: Record<string, unknown> = {
      contact_name: contactData.name,
      contact_email: contactData.email,
      company_name: companyName,
      bu_name: buName,
      invited_by: inviterName,
      access_url: accessUrl,
    };

    subject = renderTemplate(template.subject || subject, variables, { escapeValues: false });
    body_html = renderTemplate(template.body, variables, { escapeValues: true });
  }

  // Send email
  const result = await sendEmail({
    to: contactData.email,
    subject,
    html: body_html,
    from: {
      email: NO_REPLY_EMAIL,
      name: `Next ${buName}`,
    },
  });

  if (!result.success) {
    console.error(`[${requestId}] Email failed:`, result.error);
    return createErrorResponse("SERVICE_UNAVAILABLE", requestId, {
      message: result.error || "Falha ao enviar email",
    });
  }

  console.log(`[${requestId}] Partner invite email sent successfully for contact ${contact_id} via ${result.provider}`);

  return new Response(
    JSON.stringify({ 
      success: true, 
      provider: result.provider,
      email: contactData.email,
      requestId,
    }),
    { status: 200, headers: { ...corsHeaders, "Content-Type": "application/json" } }
  );
});

serve(handler);
