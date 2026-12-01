/**
 * Edge Function: process-agent-document
 * 
 * Processes uploaded documents for AI agents, extracting text content
 * for use in agent context and knowledge base.
 * 
 * @module ai-agents
 * @version 1.0.0
 * 
 * ## Features
 * - Downloads document from Supabase Storage (agent-documents bucket)
 * - Extracts text from supported formats: TXT, MD, PDF, DOCX
 * - Stores extracted content in ai_agent_documents.extracted_content
 * - Updates document status: processing → completed/error
 * 
 * ## Supported Formats
 * - TXT/MD: Direct text extraction
 * - PDF: Basic text extraction (limited, may require advanced processing)
 * - DOCX: XML-based text extraction
 * 
 * ## Authentication
 * - verify_jwt: false (internal service call)
 * - Uses SUPABASE_SERVICE_ROLE_KEY for storage/database access
 * 
 * ## Request
 * - Method: POST
 * - Body: { documentId: string } (UUID of ai_agent_documents record)
 * 
 * ## Response
 * - Success: { success: true, documentId: string, contentLength: number }
 * - Error: { error: string }
 * 
 * ## Limitations
 * - PDF extraction is basic; complex PDFs may need external OCR
 * - Content limited to ~500KB per document
 */
import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.39.3";
import { corsHeaders } from "../_shared/middleware.ts";

serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response(null, { headers: corsHeaders });
  }

  try {
    const authHeader = req.headers.get("Authorization") ?? "";
    const token = authHeader.startsWith("Bearer ") ? authHeader.slice(7).trim() : "";
    if (!token) {
      return new Response(
        JSON.stringify({ error: "Unauthorized" }),
        { status: 401, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    const { documentId } = await req.json();

    if (!documentId) {
      return new Response(
        JSON.stringify({ error: "documentId is required" }),
        { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    const supabaseUrl = Deno.env.get("SUPABASE_URL")!;
    const supabaseServiceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
    
    const supabase = createClient(supabaseUrl, supabaseServiceKey);

    const { data: authData, error: authError } = await supabase.auth.getUser(token);
    if (authError || !authData?.user) {
      return new Response(
        JSON.stringify({ error: "Unauthorized" }),
        { status: 401, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    // Get document info and parent agent scope BEFORE mutating
    const { data: doc, error: docError } = await supabase
      .from("ai_agent_documents")
      .select("id, agent_id, name, file_url, file_type, file_size, status, agent:ai_agents!inner(id, scope, bu_id)")
      .eq("id", documentId)
      .single();

    if (docError || !doc) {
      console.error("Document not found:", docError);
      return new Response(
        JSON.stringify({ error: "Document not found" }),
        { status: 404, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    // Verify caller has admin authority over the document's agent
    const agent = (doc as unknown as { agent: { id: string; scope: string; bu_id: string | null } }).agent;
    const { data: isPlatformAdmin } = await supabase.rpc("is_platform_admin", {
      _user_id: authData.user.id,
    });
    let canManage = Boolean(isPlatformAdmin);
    if (!canManage && agent?.scope === "bu" && agent.bu_id) {
      const { data: isBuAdmin } = await supabase.rpc("is_bu_admin", {
        p_user_id: authData.user.id,
        p_bu_id: agent.bu_id,
      });
      canManage = Boolean(isBuAdmin);
    }
    if (!canManage) {
      return new Response(
        JSON.stringify({ error: "Forbidden" }),
        { status: 403, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    // Update status to processing
    await supabase
      .from("ai_agent_documents")
      .update({ status: "processing" })
      .eq("id", documentId);
    console.log("Processing document:", doc.name, "Type:", doc.file_type);

    // Download file from storage
    const { data: fileData, error: downloadError } = await supabase.storage
      .from("agent-documents")
      .download(doc.file_url);

    if (downloadError || !fileData) {
      console.error("Download error:", downloadError);
      await supabase
        .from("ai_agent_documents")
        .update({ 
          status: "error", 
          processing_error: "Erro ao baixar arquivo do storage" 
        })
        .eq("id", documentId);
      
      return new Response(
        JSON.stringify({ error: "Failed to download file" }),
        { status: 500, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    let extractedContent = "";

    try {
      const fileType = doc.file_type.toLowerCase();

      if (fileType === "txt" || fileType === "md") {
        // Plain text files
        extractedContent = await fileData.text();
      } else if (fileType === "pdf") {
        // For PDF, we'll extract basic text
        // Note: Full PDF parsing requires additional libraries
        const arrayBuffer = await fileData.arrayBuffer();
        const bytes = new Uint8Array(arrayBuffer);
        
        // Simple PDF text extraction (basic approach)
        // This extracts visible text strings from PDF
        const decoder = new TextDecoder("utf-8", { fatal: false });
        const pdfText = decoder.decode(bytes);
        
        // Extract text between stream/endstream or BT/ET markers
        const textParts: string[] = [];
        
        // Try to find text in PDF streams
        const streamMatches = pdfText.matchAll(/stream\s*([\s\S]*?)endstream/gi);
        for (const match of streamMatches) {
          const content = match[1];
          // Look for text strings (Tj, TJ operators)
          const textMatches = content.matchAll(/\((.*?)\)\s*Tj/gi);
          for (const textMatch of textMatches) {
            textParts.push(textMatch[1]);
          }
        }
        
        // Also try direct text extraction for simple PDFs
        const directTextMatches = pdfText.matchAll(/\(((?:[^()\\]|\\[()\\])*)\)/g);
        for (const match of directTextMatches) {
          const text = match[1]
            .replace(/\\n/g, "\n")
            .replace(/\\r/g, "")
            .replace(/\\t/g, " ")
            .replace(/\\\(/g, "(")
            .replace(/\\\)/g, ")")
            .replace(/\\\\/g, "\\");
          
          if (text.length > 3 && /[a-zA-ZÀ-ÿ]/.test(text)) {
            textParts.push(text);
          }
        }
        
        extractedContent = textParts.join(" ").replace(/\s+/g, " ").trim();
        
        if (!extractedContent || extractedContent.length < 50) {
          // If extraction failed, mark for manual review
          extractedContent = `[PDF com extração limitada - ${doc.name}]\n\nO conteúdo deste PDF requer processamento avançado. Considere converter para TXT para melhor extração.`;
        }
      } else if (fileType === "docx" || fileType === "doc") {
        // For DOCX, extract from XML
        const arrayBuffer = await fileData.arrayBuffer();
        const bytes = new Uint8Array(arrayBuffer);
        const decoder = new TextDecoder("utf-8", { fatal: false });
        const content = decoder.decode(bytes);
        
        // Try to extract text from DOCX XML
        const textMatches = content.matchAll(/<w:t[^>]*>(.*?)<\/w:t>/gi);
        const textParts: string[] = [];
        for (const match of textMatches) {
          textParts.push(match[1]);
        }
        
        extractedContent = textParts.join(" ").replace(/\s+/g, " ").trim();
        
        if (!extractedContent || extractedContent.length < 20) {
          extractedContent = `[Documento Word - ${doc.name}]\n\nExtração automática limitada. Considere converter para TXT.`;
        }
      } else {
        extractedContent = `[Formato não suportado: ${fileType}]`;
      }
    } catch (extractError) {
      console.error("Extraction error:", extractError);
      extractedContent = `[Erro na extração do documento: ${doc.name}]`;
    }

    // Update document with extracted content
    const { error: updateError } = await supabase
      .from("ai_agent_documents")
      .update({
        status: extractedContent.startsWith("[") ? "error" : "completed",
        extracted_content: extractedContent.substring(0, 500000), // Limit to ~500KB
        processing_error: extractedContent.startsWith("[Erro") ? "Falha na extração de texto" : null,
      })
      .eq("id", documentId);

    if (updateError) {
      console.error("Update error:", updateError);
      return new Response(
        JSON.stringify({ error: "Failed to update document" }),
        { status: 500, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    console.log("Document processed successfully:", doc.name, "Content length:", extractedContent.length);

    return new Response(
      JSON.stringify({ 
        success: true, 
        documentId,
        contentLength: extractedContent.length 
      }),
      { headers: { ...corsHeaders, "Content-Type": "application/json" } }
    );
  } catch (error) {
    console.error("Process error:", error);
    return new Response(
      JSON.stringify({ error: error instanceof Error ? error.message : "Unknown error" }),
      { status: 500, headers: { ...corsHeaders, "Content-Type": "application/json" } }
    );
  }
});
