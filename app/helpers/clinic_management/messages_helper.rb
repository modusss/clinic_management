module ClinicManagement
  module MessagesHelper

    LEAD_MESSAGE_TYPE_DETAILS = {
      "Antes do atendimento" => {
        "confirmação" => ["Confirmação — 1 dia antes", "Na véspera do atendimento", "Pacientes agendados", "Solicita a confirmação de presença para o dia seguinte."],
        "lembrete" => ["Lembrete — no mesmo dia", "No dia do atendimento", "Pacientes agendados que ainda não compareceram", "Lembra ao paciente do atendimento marcado para hoje."]
      },
      "Recuperação de pacientes ausentes" => {
        "recuperação_mesmo_dia" => ["Recuperação — no mesmo dia", "No dia do atendimento", "Pacientes ausentes elegíveis", "Incentiva o comparecimento ou um novo agendamento."],
        "remarcação" => ["Remarcação — 1 dia depois", "No dia seguinte à data agendada", "Pacientes que não compareceram", "Incentiva a remarcação do atendimento perdido."],
        "recuperação_dois_dias" => ["Recuperação — 2 dias depois", "2 dias após a data agendada", "Pacientes ausentes elegíveis", "Incentiva um novo agendamento."],
        "recuperação_sete_dias" => ["Recuperação — 7 dias depois", "7 dias após a data agendada", "Pacientes ausentes elegíveis", "Retoma o contato com quem não compareceu."],
        "recuperação_quinze_dias" => ["Recuperação — 15 dias depois", "15 dias após a data agendada", "Pacientes ausentes elegíveis", "Oferece uma nova oportunidade de atendimento."],
        "recuperação_dois_meses" => ["Recuperação — 2 meses depois", "2 meses de calendário após a data agendada", "Pacientes ausentes elegíveis", "Busca reativar pacientes que perderam o atendimento."]
      },
      "Após o atendimento" => {
        "pós_atendimento" => ["Pós-atendimento — 1 dia depois", "No dia seguinte ao atendimento", "Pacientes com presença registrada", "Permite agradecer a presença ou solicitar uma avaliação."]
      },
      "Outras mensagens" => {
        "outro" => ["Outro — mensagem personalizada", "Sem intervalo automático definido pelo tipo", "Conforme utilização", "Mensagem personalizada para uso conforme a necessidade."]
      }
    }.freeze

    def lead_message_type_groups
      LEAD_MESSAGE_TYPE_DETAILS.map do |group, types|
        [group, types.filter_map { |key, details| [details.first, key] if LeadMessage.message_types.key?(key) }]
      end
    end

    def lead_message_type_details
      LEAD_MESSAGE_TYPE_DETAILS.values.reduce({}, :merge)
    end

    # Human-readable label for one value stored in appointment.messages_sent.
    # ESSENTIAL: Meta automation persists meta:API_SLUG; UI must show display_title / LeadMessage name.
    #
    # @param stored_name [String]
    # @return [String]
    def appointment_message_sent_display_label(stored_name)
      raw = stored_name.to_s.strip
      meta_slug = raw.match(/\Ameta:(.+)\z/i)&.[](1)
      return raw unless meta_slug

      template = meta_template_for_appointment_message_label(meta_slug)
      return template.display_title if template

      humanize_meta_tracking_slug(meta_slug)
    end

    # Comma-separated labels for the "Mensagens enviadas" table column.
    #
    # @param messages_sent [Array<String>, nil]
    # @return [String]
    def format_appointment_messages_sent(messages_sent)
      Array(messages_sent)
        .filter_map { |name| name.presence && appointment_message_sent_display_label(name) }
        .join(", ")
    end

    def get_lead_messages(lead, appointment)
      # Only show messages for the current referral if user is a referral, otherwise show global messages
      if referral?(current_user)
        # Referrals: agrupar apenas por service_type
        LeadMessage.includes(:service_type)
          .joins(:service_type)
          .where(referral_id: user_referral.id)
          .where(clinic_management_service_types: { removed: false })
          .group_by { |m| m.service_type&.name || 'Sem categoria' }
      else
        # Não-referrals: agrupar por tipo (Personalizadas vs Globais) e depois por service_type
        messages = LeadMessage.includes(:service_type)
          .joins(:service_type)
          .where(referral_id: nil)
          .where(clinic_management_service_types: { removed: false })
        
        # Separar mensagens personalizadas das globais
        personalizadas = messages.select { |m| m.message_type == 'outro' }
        globais = messages.select { |m| m.message_type != 'outro' }
        
        result = {}
        
        # Adicionar mensagens personalizadas
        if personalizadas.any?
          personalizadas_por_tipo = personalizadas.group_by { |m| m.service_type&.name || 'Sem categoria' }
          personalizadas_por_tipo.each do |service_name, msgs|
            result["📝 Personalizadas - #{service_name}"] = msgs
          end
        end
        
        # Adicionar mensagens globais
        if globais.any?
          globais_por_tipo = globais.group_by { |m| m.service_type&.name || 'Sem categoria' }
          globais_por_tipo.each do |service_name, msgs|
            result["🌐 Mensagens Globais - #{service_name}"] = msgs
          end
        end
        
        result
      end
    end

    # ESSENTIAL: Single efficient query - O(1) instead of loading ALL appointments.
    # Previous implementation loaded every appointment into memory (very slow with many records).
    # skip_query: true => return fallback immediately (for new form, no DB hit).
    def get_sample_appointment_for_preview(skip_query: false)
      return build_sample_appointment_fallback if skip_query

      apt = ClinicManagement::Appointment
        .joins(:invitation, :service, :lead)
        .where("clinic_management_invitations.patient_name IS NOT NULL AND clinic_management_invitations.patient_name != ''")
        .where("clinic_management_leads.name IS NOT NULL AND clinic_management_leads.name != ''")
        .where("clinic_management_services.date IS NOT NULL")
        .includes(invitation: :lead, service: :service_type)
        .order(Arel.sql("RANDOM()"))
        .limit(1)
        .first

      return apt if apt

      build_sample_appointment_fallback
    end

    def build_sample_appointment_fallback
      scheduled_start = Time.parse("14:20")
      scheduled_end = Time.parse("14:40")

      OpenStruct.new(
        invitation: OpenStruct.new(
          patient_name: "João Silva Santos",
          lead: OpenStruct.new(name: "João Silva Santos")
        ),
        service: OpenStruct.new(
          date: Date.current + 3.days,
          start_time: Time.parse("14:00"),
          end_time: Time.parse("17:30")
        ),
        effective_start_time: scheduled_start,
        effective_end_time: scheduled_end
      )
    end

    def format_placeholder_preview(text, appointment)
      return text unless appointment

      lead_name = appointment.invitation&.lead&.name || appointment.invitation&.patient_name || "Nome do Paciente"
      first_name = lead_name.split.first || "Primeiro"
      service_date = appointment.service&.date || Date.current
      time_variables = AppointmentMessageTimeResolver.resolve(appointment)

      # Format date components
      weekday = I18n.l(service_date, format: '%A').capitalize
      formatted_date = service_date.strftime('%d/%m/%y')
      month_name = I18n.l(service_date, format: '%B').capitalize
      day_number = service_date.strftime('%d')
      # Generate sample self-booking link for preview (only when account has self_booking_enabled)
      sample_booking_link = (defined?(current_account) && current_account&.self_booking_enabled?) ? generate_sample_self_booking_link(appointment) : ""

      # Replace placeholders
      result = text.gsub('{NOME_COMPLETO_PACIENTE}', lead_name)
                   .gsub('{PRIMEIRO_NOME_PACIENTE}', first_name)
                   .gsub('{DIA_SEMANA_ATENDIMENTO}', weekday)
                   .gsub('{DATA_DO_ATENDIMENTO}', formatted_date)
                   .gsub('{MES_DO_ATENDIMENTO}', month_name)
                   .gsub('{DIA_ATENDIMENTO_NUMERO}', day_number)
                   .gsub('{LINK_AUTO_MARCACAO}', sample_booking_link)

      time_variables.each do |placeholder, value|
        result = result.gsub("{#{placeholder}}", value)
      end

      result
    end

    # ============================================================================
    # Generate Sample Self-Booking Link for Preview
    # 
    # Creates a sample URL for the message preview. Uses actual lead data if available,
    # otherwise generates a placeholder URL.
    # 
    # ESSENTIAL: For preview purposes, we show both:
    # 1. ref (referral attribution) - if lead has attributed referral (180-day grace period)
    # 2. reg_by (registered by) - if there's a current_user logged in
    # 
    # This helps users understand how the final link will look with all parameters.
    # 
    # @param appointment [Appointment] The appointment to get lead from
    # @return [String] Sample URL for preview
    # ============================================================================
    def generate_sample_self_booking_link(appointment)
      lead = appointment&.invitation&.lead
      # Use :: prefix to access the main app's ApplicationController, not the engine's
      base_url = ::ApplicationController.app_url.chomp('/')
      
      if lead.present? && lead.respond_to?(:self_booking_token!)
        begin
          token = lead.self_booking_token!
          
          # Build URL parameters for preview
          url_params = []
          
          # 1. Check if lead has an attributed referral (within 180-day grace period)
          attributed_referral = lead.respond_to?(:current_attributed_referral) ? lead.current_attributed_referral : nil
          url_params << "ref=#{attributed_referral.id}" if attributed_referral.present?
          
          # 2. Include reg_by if there's a current user (shows who shared the link)
          if defined?(current_user) && current_user.present?
            url_params << "reg_by=#{current_user.id}"
          end
          
          # Build final URL
          if url_params.any?
            "#{base_url}/clinic_management/self_booking/#{token}?#{url_params.join('&')}"
          else
            "#{base_url}/clinic_management/self_booking/#{token}"
          end
        rescue => e
          # Fallback if token generation fails
          "#{base_url}/clinic_management/self_booking/EXEMPLO_TOKEN"
        end
      else
        # Fallback for sample data without real lead
        "#{base_url}/clinic_management/self_booking/EXEMPLO_TOKEN"
      end
    end

    # Check if Evolution API can be used based on user type and instance connection status
    # Supports multiple instances for referrals (new system)
    def can_use_evolution_api?
      if Rails.env.development?
        return true
      end
      if referral?(current_user)
        # For referral users, check if they have any connected instance
        # Uses new has_connected_instances? method that supports multiple instances
        referral = user_referral
        referral&.has_connected_instances? == true
      else
        # For non-referral users, always prefer tenant-aware account context.
        # ESSENTIAL: using Account.first may read another tenant's connection flag
        # and incorrectly block Evolution API checks in clinic absent flow.
        account = if defined?(current_account) && current_account.present?
          current_account
        else
          Account.first
        end

        account&.instance_2_connected == true
      end
    end

    # Generate a specific variation of a message with random options
    def generate_random_variation(text, appointment, seed)
      # First replace placeholders with patient data
      processed_text = format_placeholder_preview(text, appointment)
      
      # Then process random options [option1|option2|option3]
      processed_text.gsub(/\[([^\]]+)\]/) do |match|
        options = $1.split('|').map(&:strip)
        # Use seed to ensure different variations
        index = (seed.to_f * options.length).floor % options.length
        options[index]
      end
    end

    # Meta bulk send on clinic absent patients screen (staff only).
    # ESSENTIAL: Checks membership in the CURRENT account, not the first/last
    # membership, so a referral in another account cannot grant access here.
    #
    # @return [Boolean]
    def can_use_meta_bulk_for_absent?
      # This helper is used in each of the 50 rendered patient rows as well as
      # the filter/panel. The result is stable within a request: don't perform
      # WABA/phone/template queries dozens of times during one page load.
      return @can_use_meta_bulk_for_absent if defined?(@can_use_meta_bulk_for_absent)

      @can_use_meta_bulk_for_absent = (
        defined?(current_account) && current_account.present? &&
        current_user.present? &&
        current_account.meta_whatsapp_enabled? &&
        meta_bulk_absent_role_allowed? &&
        meta_bulk_account_operational? &&
        bulk_meta_phone_for_absent&.can_send_message?
      ) || false
    rescue StandardError => e
      Rails.logger.warn("[MessagesHelper] can_use_meta_bulk_for_absent? failed: #{e.class}: #{e.message}")
      @can_use_meta_bulk_for_absent = false
    end

    # Approved, current, campaign-sendable templates from the WABA that owns
    # the number displayed in the bulk panel. A template may have been created
    # directly in Meta, so availability must never depend on a legacy
    # ClinicManagement::LeadMessage source record.
    #
    # @return [Array<Hash>] :template, :label, :had_variation_blocks
    def absent_meta_bulk_templates(phone = nil)
      return [] unless defined?(current_account) && current_account.present?
      return [] unless can_use_meta_bulk_for_absent?
      return [] unless MetaTemplate.respond_to?(:from_lead_message)

      phone ||= bulk_meta_phone_for_absent
      return [] unless phone&.meta_business_account&.active?

      templates = MetaTemplate
                    .where(meta_business_account_id: phone.meta_business_account_id)
                    .approved
                    .current_versions
      templates = templates.includes(:meta_business_account)
      templates = templates.select(&:campaign_sendable?)

      templates.map do |template|
        {
          template: template,
          # The Meta API slug is technical; staff must choose by the human title
          # configured in LPóticas or inherited from the linked clinical message.
          label: template.display_title,
          had_variation_blocks: template.try(:had_variation_blocks?)
        }
      end.sort_by { |row| row[:label].to_s.downcase }
    end

    # All active Meta numbers available to this account for the absent-patient
    # screen. The clinic-oriented number remains first/default, but staff may
    # choose another connected WABA (for example the optical-store account).
    #
    # ESSENTIAL: Do not filter by can_send_message? here. A number may be at its
    # daily quota while still being a valid selectable account number; hiding it
    # silently removes the operator's ability to choose it and obscures why a
    # send cannot proceed. The campaign service remains the final send guard.
    def absent_meta_bulk_phones
      account = current_account
      return [] unless account

      phones = MetaPhoneNumber
                 .includes(:meta_business_account)
                 .joins(:meta_business_account)
                 .merge(MetaBusinessAccount.active.where(account_id: account.id))
                 .active
                 .select(&:has_access_token?)

      default_phone = bulk_meta_phone_for_absent
      phones.sort_by { |phone| [phone.id == default_phone&.id ? 0 : 1, phone.meta_business_account.display_name.downcase, phone.id] }
    end

    # Readiness summary for Meta bulk panel on absent screen.
    #
    # @return [Hash]
    def absent_meta_readiness
      phone = bulk_meta_phone_for_absent
      templates = absent_meta_bulk_templates

      {
        ready: can_use_meta_bulk_for_absent? && templates.any? && phone&.can_send_message?,
        phone_display: phone&.display_phone,
        templates_count: templates.size,
        meta_config_path: "/admin/accounts/#{current_account&.id}/meta_whatsapp"
      }
    end

    private

    # @param slug [String]
    # @return [MetaTemplate, nil]
    def meta_template_for_appointment_message_label(slug)
      account = current_account if respond_to?(:current_account)
      return nil unless account

      MetaTemplate
        .joins(:meta_business_account)
        .where(meta_business_accounts: { account_id: account.id })
        .find_by("LOWER(meta_templates.name) = ?", slug.downcase)
    end

    # Fallback when MetaTemplate row was removed but tracking key remains on the appointment.
    #
    # @param slug [String]
    # @return [String]
    def humanize_meta_tracking_slug(slug)
      slug.to_s
        .sub(/\A[a-z]{2,3}_\d+_/i, "")
        .sub(/_v\d+\z/i, "")
        .tr("_", " ")
        .split
        .map(&:capitalize)
        .join(" ")
    end

    # @return [Boolean]
    def meta_bulk_absent_role_allowed?
      return false unless current_user.present?

      role = current_user.memberships.find_by(account_id: current_account.id)&.role
      return false unless current_account.respond_to?(:meta_bulk_absent_role_allowed?)

      current_account.meta_bulk_absent_role_allowed?(role)
    end

    # @return [Boolean]
    def meta_bulk_account_operational?
      return false unless current_account.respond_to?(:meta_inbox_operational?)

      current_account.meta_inbox_operational?
    end

    # Resolves the Meta phone for absent-patient recovery. When an account has
    # multiple WABAs, prefer the one with the most approved clinic templates so
    # this clinical surface never silently falls back to a retail WABA simply
    # because it was created first.
    #
    # @return [MetaPhoneNumber, nil]
    def bulk_meta_phone_for_absent
      return @bulk_meta_phone_for_absent if defined?(@bulk_meta_phone_for_absent)

      account = current_account
      return nil unless account

      phones = MetaPhoneNumber
                 .joins(:meta_business_account)
                 .merge(MetaBusinessAccount.active.where(account_id: account.id))
                 .active
                 .select(&:has_access_token?)
      return @bulk_meta_phone_for_absent = nil if phones.empty?

      clinic_template_counts = MetaTemplate
                                 .where(meta_business_account_id: phones.map(&:meta_business_account_id))
                                 .approved
                                 .current_versions
                                 .for_domain("clinic")
                                 .group(:meta_business_account_id)
                                 .count

      @bulk_meta_phone_for_absent = phones.min_by do |phone|
        [-clinic_template_counts.fetch(phone.meta_business_account_id, 0), phone.id]
      end
    end

  end
end
