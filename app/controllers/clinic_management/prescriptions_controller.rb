  module ClinicManagement
    class PrescriptionsController < ApplicationController
      before_action :set_appointment, except: [:index_today, :generate_order_pdf, :search_index_today, :index_next, :index_before, :force_confirmation_today, :force_confirmation_next, :force_reminder_today, :confirmation_jobs_status, :cancel_confirmation_queue]
      skip_before_action :redirect_doctor_users, if: -> { %w[index_today show_today new_today edit_today update create search_index_today].include?(action_name) || (action_name == "pdf" && !user_signed_in?) }
      skip_before_action :authenticate_user!, only: [:pdf]
      # ESSENTIAL: only a verified external PDF fetch bypasses session role redirects.
      prepend_before_action :authorize_prescription_pdf!, only: [:pdf]
      skip_before_action :redirect_referral_users, only: [:pdf], if: -> { !user_signed_in? }
      before_action :set_view_type, only: [:index_today, :index_next, :index_before]
      include GeneralHelper, PrescriptionsHelper
      include MessagesHelper
      helper_method :can_use_evolution_api?, :can_use_meta_bulk_for_absent?
      helper_method :bulk_interval_margin_percent, :bulk_interval_default_seconds, :bulk_interval_min_seconds, :bulk_interval_max_seconds
      helper_method :absent_meta_bulk_templates, :absent_meta_readiness

      def bulk_interval_margin_percent = ClinicManagement::LeadsController::BULK_INTERVAL_MARGIN_PERCENT
      def bulk_interval_default_seconds = ClinicManagement::LeadsController::BULK_INTERVAL_DEFAULT_SECONDS
      def bulk_interval_min_seconds = ClinicManagement::LeadsController::BULK_INTERVAL_MIN_SECONDS
      def bulk_interval_max_seconds = ClinicManagement::LeadsController::BULK_INTERVAL_MAX_SECONDS

      def index

      end

      def index_today
        # ESSENTIAL: Eager load to avoid N+1 in mapping_rows/process_appointments_data.
        # Each row renders phone_with_message_tracking (lead_interactions), set_conversion_link (leads_conversion),
        # and other partials - without includes this causes 10+ queries per appointment.
        # ESSENTIAL: Filter by current_service_location_id so menu links obey the selected region.
        @services = Service
          .for_location(current_service_location_id)
          .where(date: Date.current)
          .order(:start_time)
          .includes(:service_location, appointments: [
            :prescription,
            :service,
            { invitation: { lead: [{ leads_conversion: :customer }, { lead_interactions: :user }] } }
          ])
        @rows = mapping_rows(@services)

        # Only today's appointments from the selected service location can be selected.
        @today_bulk_enabled = !helpers.doctor?(current_user) && !helpers.referral?(current_user) &&
                              (can_use_evolution_api? || can_use_meta_bulk_for_absent?)
        if @today_bulk_enabled
          today_appointments = @services.flat_map(&:appointments).index_by(&:id)
          @today_bulk_leads = today_appointments.values.filter_map { |ap| ap.invitation&.lead }.uniq(&:id)
          @rows.each do |period_rows|
            period_rows.each do |row|
              next unless (appointment_id = row.first[:row_id].to_s[/\Aappointment-row-(\d+)\z/, 1])

              ap = today_appointments[appointment_id.to_i]
              lead = ap&.invitation&.lead
              next unless lead

              checkbox = helpers.check_box_tag(nil, lead.id, false,
                class: 'w-5 h-5 mr-2 align-middle cursor-pointer',
                data: { bulk_message_target: 'leadCheckbox', lead_id: lead.id, lead_phone: lead.phone,
                        lead_name: lead.name, action: 'change->bulk-message#updateCounter' })
              row.first[:content] = helpers.safe_join([checkbox, row.first[:content].to_s])
            end
          end
        end

        # Check if WhatsApp instance 2 (clinica) is connected for confirmation button
        @instance_2_connected = clinic_confirmation_channel_available?
      end

      # POST /prescriptions/force_confirmation_today
      # Forces execution of ConfirmationAppointmentJob for today's appointments
      # Useful when the scheduled job failed to run or needs to be re-executed
      def force_confirmation_today
        account = Account.first
        
        unless clinic_confirmation_channel_available?
          flash[:alert] = "Nenhum canal disponível para confirmações clínicas. Verifique Evolution/Meta."
          redirect_to index_today_path and return
        end
        
        # Enqueue the job asynchronously (doesn't block the request)
        # Parameters: with_delay=false (send immediately), target_date="today"
        ConfirmationAppointmentJob.perform_later(false, "today")
        
        flash[:notice] = "Mensagens de confirmação para hoje foram enfileiradas! O envio está sendo processado em segundo plano."
        redirect_to index_today_path
      end

      # POST /prescriptions/force_reminder_today
      # Forces execution of ReminderMessageJob for today's appointments
      # Sends reminder messages (lembrete) to patients with appointments scheduled for today
      def force_reminder_today
        account = Account.first
        
        unless clinic_confirmation_channel_available?
          flash[:alert] = "Nenhum canal disponível para confirmações clínicas. Verifique Evolution/Meta."
          redirect_to index_today_path and return
        end
        
        ReminderMessageJob.perform_later(false)
        
        flash[:notice] = "Mensagens de lembrete para hoje foram enfileiradas! O envio está sendo processado em segundo plano."
        redirect_to index_today_path
      end

      # POST /prescriptions/force_confirmation_next
      # Forces execution of ConfirmationAppointmentJob for the next available day's appointments
      # Same use case as force_confirmation_today, but for the next date with scheduled services
      def force_confirmation_next
        account = Account.first
        
        unless clinic_confirmation_channel_available?
          flash[:alert] = "Nenhum canal disponível para confirmações clínicas. Verifique Evolution/Meta."
          redirect_to index_next_path and return
        end
        
        next_date = Service.for_location(current_service_location_id).where('date > ?', Date.current).order(:date).pluck(:date).first
        unless next_date
          flash[:alert] = "Nenhum atendimento futuro encontrado."
          redirect_to index_next_path and return
        end
        
        ConfirmationAppointmentJob.perform_later(false, next_date)
        
        flash[:notice] = "Mensagens de confirmação para #{next_date.strftime('%d/%m/%Y')} foram enfileiradas! O envio está sendo processado em segundo plano."
        redirect_to index_next_path
      end

      # GET /prescriptions/confirmation_jobs_status?target=today|next
      # JSON for the force-confirmation card: date/location-scoped GoodJob sends
      # for both Evolution and Meta, plus the confirmation orchestrator.
      def confirmation_jobs_status
        if doctor_user? || referral_user?
          head :forbidden and return
        end

        target = params[:target].to_s
        unless %w[today next].include?(target)
          head :bad_request and return
        end

        orch_count = pending_confirmation_orchestrator_count(target)
        date = confirmation_queue_date(target)
        counts = date ? ClinicManagement::ConfirmationQueueControl.new(service_date: date, service_location_id: current_service_location_id).status : { pending: 0, queued: 0, running: 0, scheduled_for_later: 0 }
        send_count = counts[:pending]

        busy = orch_count.positive? || send_count.positive?

        render json: {
          busy: busy,
          orchestrator_pending: orch_count,
          confirmation_sends_pending: send_count,
          confirmation_sends_queued: counts[:queued],
          confirmation_sends_running: counts[:running],
          confirmation_sends_scheduled_for_later: counts[:scheduled_for_later],
          target: target
        }
      end

      # Cancels only unstarted confirmation sends for the date/location displayed
      # in this page. Does not cancel other automation, and cannot stop API calls
      # already executing in a worker.
      def cancel_confirmation_queue
        if doctor_user? || referral_user?
          head :forbidden and return
        end

        target = params[:target].to_s
        unless %w[today next].include?(target)
          head :bad_request and return
        end

        redirect_path = target == "today" ? index_today_path : index_next_path
        date = confirmation_queue_date(target)
        unless date && params[:service_date].to_s == date.to_s
          redirect_to redirect_path, alert: "A data dos atendimentos mudou. Atualize a página e tente novamente." and return
        end

        result = ClinicManagement::ConfirmationQueueControl.new(
          service_date: date, service_location_id: current_service_location_id
        ).cancel!

        if result[:blocked]
          redirect_to redirect_path, alert: "Ainda existe um orquestrador em execução ou agendado. Aguarde a preparação da fila antes de cancelar."
        else
          redirect_to redirect_path, notice: "#{result[:cancelled]} envio(s) de confirmação ainda não iniciado(s) cancelado(s). Envios já iniciados podem concluir normalmente."
        end
      end

      # GET /prescriptions/index_next
      # Shows all services scheduled for the next available day after today (not including today).
      # ESSENTIAL: Filter by current_service_location_id so menu links obey the selected region.
      def index_next
        base_scope = Service.for_location(current_service_location_id)
        @next_date = base_scope.where('date > ?', Date.current).order(:date).pluck(:date).first
        # ESSENTIAL: Same eager loading as index_today to avoid N+1
        @services = if @next_date
          base_scope
            .where(date: @next_date)
            .order(:start_time)
            .includes(:service_location, appointments: [
              :prescription,
              :service,
              { invitation: { lead: [{ leads_conversion: :customer }, { lead_interactions: :user }] } }
            ])
        else
          Service.none
        end
        @rows = mapping_rows(@services)
        @instance_2_connected = clinic_confirmation_channel_available?
      end

      # GET /prescriptions/index_before
      # Shows all services from the previous day that has at least one service.
      # ESSENTIAL: Filter by current_service_location_id so menu links obey the selected region.
      def index_before
        base_scope = Service.for_location(current_service_location_id)
        before_date = base_scope.where('date < ?', Date.current).order(date: :desc).pluck(:date).first
        @services = if before_date
          base_scope
            .where(date: before_date)
            .order(:start_time)
            .includes(:service_location, appointments: [
              :prescription,
              :service,
              { invitation: { lead: [{ leads_conversion: :customer }, { lead_interactions: :user }] } }
            ])
        else
          Service.none
        end
        @rows = mapping_rows(@services)
      end

      def show_today
        @prescription = @appointment.prescription
      end

      def show
        @prescription = @appointment.prescription
      end
    
      def generate_order_pdf
        @order_number = params[:order_number]
        respond_to do |format|
          format.html
          format.pdf do
            render pdf: "ordem_#{@order_number}",
                  template: "clinic_management/prescriptions/order_pdf",
                  formats: [:html],
                  encoding: "UTF-8",
                  page_height: '80',
                  page_width: '80',
                  margin: { top: '5mm', bottom: '5mm', left: '5mm', right: '5mm' },
                  dpi: '300'
          end
        end
      end
      

      def pdf
        @prescription = @appointment.prescription
        return head :not_found unless @prescription && @prescription.id.to_s == params[:id].to_s
        # Never resolve an external PDF against an unrelated default account.
        @account = current_account
        response.headers["Cache-Control"] = "private, no-store"
        response.headers["Referrer-Policy"] = "no-referrer"
        # ESSENTIAL: Footer must use clinic contact/logo (Organização → Contato da clínica), not ótica.
        @company_contact = @account&.account_clinic_contact_info

        respond_to do |format|
          format.html
          format.pdf do
              render pdf: "receita", 
              template: "clinic_management/prescriptions/pdf", 
              formats: [:html],
              encoding: "UTF-8",
              page_size: "A4",
              margin: { top: 10, bottom: 10, left: 10, right: 10 },
              dpi: 300,
              zoom: 1,
              orientation: "Portrait"
          end
        end  
      end

      def search_index_today
        query = params[:q].to_s.strip

        if query.present?
          # ESSENTIAL: Search through SQL instead of Ruby filtering. Production can have many
          # appointments per day, and loading all rows before matching makes the external-location
          # search fragile and harder to diagnose.
          @appointments = today_search_appointments(query)
          @rows = process_appointments_data(@appointments)
        else
          @appointments = []
          @rows = []
        end
        respond_to do |format|
          prescription = @appointments&.first&.prescription
          if @rows.size == 1 && prescription.present?
            content = render_to_string(partial: "clinic_management/prescriptions/search_patient_info", locals: { prescription: prescription })
          else
            content = ""
          end
          format.turbo_stream do
              render turbo_stream: [
                    turbo_stream.update("appointments-results", helpers.data_table(@rows, 3)),
                    turbo_stream.update("appointment-info", content)
              ]
          end
        end   
      end

      def new
        new_settings
      end

      def new_today
        new_settings
        @lead = @appointment.lead
        # Busca todas as receitas anteriores do lead, ordenadas da mais recente para a mais antiga
        @previous_prescriptions = ClinicManagement::Prescription
          .joins(:appointment)
          .where(clinic_management_appointments: { lead_id: @lead.id })
          .order(created_at: :desc)
        # Buscar exames anteriores (appointments), exceto o atual
        @previous_appointments = @lead.appointments
          .where.not(id: @appointment.id)
          .includes(:service, :invitation)
          .order('clinic_management_services.date DESC')
      end

      def create
        @prescription = @appointment.build_prescription(prescription_params)
        @prescription.doctor_name = current_user.name if helpers.doctor?(current_user)
        if @prescription.save
          @appointment.attendance = true
          @appointment.save
          if request.referrer.include?("new_today")
            redirect_to index_today_path, notice: "Receita lançada com sucesso."
          else
            redirect_to lead_path(@appointment.lead), notice: "Receita lançada com sucesso."
          end
        else
          render :new
        end
      end

      def edit
        @prescription = @appointment.prescription
      end

      def edit_today
        @prescription = @appointment.prescription
      end

      def update
        @prescription = @appointment.prescription
        @prescription.doctor_name = current_user.name if helpers.doctor?(current_user)
        if @prescription.update(prescription_params)
          if request.referrer.include?("edit_today")
            redirect_to show_today_appointment_prescription_path(@appointment, @prescription), notice: "Receita atualizada com sucesso."
          else
            redirect_to appointment_prescription_path(@appointment), notice: "Receita atualizada com sucesso."
          end
        else
          render :edit
        end
      end

      def destroy
        @prescription = @appointment.prescription
        @prescription.destroy
        redirect_to @appointment, notice: "Receita excluída com sucesso."
      end

      def send_whatsapp
        @prescription = @appointment.prescription
        return head :not_found unless @prescription && current_account
        token = PrescriptionPdfAccess.generate(prescription: @prescription, account: current_account)
        pdf_url = pdf_appointment_prescription_url(@appointment, @prescription, format: :pdf,
                                                   token: token, host: Rails.application.config.action_mailer.default_url_options[:host])
        phone = @appointment.lead.phone
        response = helpers.send_api_zap_pdf(pdf_url, "Dados do teste de vista optométrico", phone, false, account: current_account)

        respond_to do |format|
          format.js do
            if response.success?
              flash.now[:notice] = "Receita enviada com sucesso!"
            else
              flash.now[:alert] = "Falha ao enviar a receita."
            end
          end
        end

        # redirect_to appointment_prescription_path(@appointment)
      end

      private

      # Session users retain existing role checks; anonymous callers need a
      # short-lived token scoped to both route IDs and the sending account.
      def authorize_prescription_pdf!
        if user_signed_in?
          return head :forbidden unless current_account && helpers.current_membership
          return
        end

        return head :unauthorized unless request.format.pdf?

        account_id = PrescriptionPdfAccess.account_id(token: params[:token],
          appointment_id: params[:appointment_id], prescription_id: params[:id])
        @current_account = Account.find_by(id: account_id, clinic_module_enabled: true) if account_id
        head :unauthorized unless @current_account
      end

      def clinic_confirmation_channel_available?
        account = Account.first
        account&.instance_2_connected ||
          (account&.effective_clinic_automation_channel == "meta" && account.clinic_automation_meta_available?)
      end

      def confirmation_queue_date(target)
        target == "today" ? Date.current : next_service_date_after_today_for_status
      end

      ORCHESTRATOR_JOB_CLASS = "ConfirmationAppointmentJob"

      # Pending ConfirmationAppointmentJob rows in GoodJob (queued or running).
      # @param target [String] "today" | "next"
      def pending_confirmation_orchestrator_count(target)
        scope = good_job_pending_scope(ORCHESTRATOR_JOB_CLASS)
        case target
        when "today"
          scope.where(
            "serialized_params::text LIKE ? OR serialized_params::text LIKE ?",
            '%"today"%',
            "%#{Date.current}%"
          ).count
        when "next"
          nd = next_service_date_after_today_for_status
          return 0 unless nd
          scope.where("serialized_params::text LIKE ?", "%#{nd}%").count
        else
          0
        end
      end

      def good_job_pending_scope(job_class)
        GoodJob::Job.unscoped.where(job_class: job_class, finished_at: nil)
      end

      # Aligns with index_next / force_confirmation_next service date for the current location filter.
      def next_service_date_after_today_for_status
        Service.for_location(current_service_location_id)
          .where("date > ?", Date.current)
          .order(:date)
          .pick(:date)
      end

      # Location used by the today search endpoint.
      # @return [String, nil] explicit location param, "all", or current navbar location
      def search_service_location_id
        return current_service_location_id if doctor_user? || referral_user?
        return current_service_location_id unless params.key?(:service_location_id)

        params[:service_location_id].presence
      end

      # Services searched by index_today. Prefer explicit IDs from the rendered page
      # and fall back to the selected location when older cached markup submits.
      # @return [Array<Integer>]
      def search_service_ids
        service_ids = Array.wrap(params[:service_ids]).reject(&:blank?)
        visible_scope = Service.for_location(search_service_location_id).where(date: Date.current)
        return visible_scope.where(id: service_ids).pluck(:id) if service_ids.any?

        visible_scope.pluck(:id)
      end

      # Finds today's appointments matching the patient name inside the same location context as
      # index_today. The endpoint receives service_ids from the rendered page, but production may
      # temporarily submit older cached markup without those hidden fields; in that case the scope
      # falls back to the location param/session through search_service_ids.
      #
      # @param query [String] patient name fragment typed by the user
      # @return [Array<ClinicManagement::Appointment>]
      def today_search_appointments(query)
        service_ids = search_service_ids
        return [] if service_ids.blank?

        escaped_query = ActiveRecord::Base.sanitize_sql_like(query.downcase)

        Appointment
          .joins(:service, :invitation)
          .includes(
            :prescription,
            :service,
            invitation: { lead: [:leads_conversion, { lead_interactions: :user }] }
          )
          .where(service_id: service_ids)
          .where("LOWER(clinic_management_invitations.patient_name) LIKE ?", "%#{escaped_query}%")
          .order(Arel.sql(
            "clinic_management_services.start_time ASC, " \
            "clinic_management_appointments.scheduled_at ASC NULLS FIRST, " \
            "clinic_management_invitations.patient_name ASC"
          ))
          .to_a
      end

      def set_view_type
        cookie_name = case action_name
                      when "index_next" then :preferred_prescriptions_next_view
                      when "index_before" then :preferred_prescriptions_before_view
                      else :preferred_prescriptions_today_view
                      end
        @view_type = resolve_cards_table_view_type(cookie_name)
      end

      def mapping_rows(services)
        services.map do |service|
          # Filtra as appointments para remover aquelas onde appointment.invitation é nil
          appointments = service.appointments
                                .select { |ap| ap.invitation.present? }
                                .sort_by { |ap| [ap.scheduled_at || Time.zone.at(0), ap.invitation.patient_name] }
          process_appointments_data(appointments)
        end
      end
      
      

      def process_appointments_data(appointments)
        appointments.map.with_index(1) do |ap, index|
          invitation = ap&.invitation
          lead = invitation&.lead
          next unless (invitation.present?) && (lead.present?) && (ap.present?) && (lead.name.present?) 
    
          if helpers.doctor?(current_user)
            # ESSENTIAL: Do not filter by attendance server-side — doctor_attendance_filter Stimulus
            # toggles Presentes (default) vs Ausentes (not yet marked present) on index_today.
            attendance_status = ap.attendance == true ? "present" : "absent"
            patient_state = helpers.appointment_patient_filter_state(ap)
            [
              {
                header: "#",
                content: index,
                row_id: "doctor-appointment-#{ap.id}",
                attendance_status: attendance_status,
                patient_state: patient_state,
                patient_name: invitation.patient_name.to_s
              },
              {header: "Paciente", content: invitation.patient_name, class: "size_20 nowrap patient-name"},
              {header: "Horário definido", content: ap.scheduled_time_label, class: "nowrap"},
              {header: "Comparecimento", content: ap.attendance == true ? "sim" : "--"},
              {header: "Receita", content: prescription_link(ap), class: "nowrap"}
            ]
          else
            attendance_status = ap.attendance == true ? "present" : "absent"
            patient_state = helpers.appointment_patient_filter_state(ap)
            [
              {
                header: "#",
                content: index,
                row_id: "appointment-row-#{ap.id}",
                attendance_status: attendance_status,
                patient_state: patient_state,
                patient_name: invitation.patient_name.to_s
              },
              {
                header: "Paciente", 
                content: render_to_string(
                  partial: "clinic_management/leads/patient_name_with_edit_button", 
                  locals: { invitation: ap.invitation }
                ).html_safe, 
                class: "nowrap size_20 patient-name"
              },   
              {header: "Status", content: helpers.format_status_and_attendance(ap), id: "status-#{ap.id}", class: helpers.status_class(ap) },          
              {header: "Horário definido", content: ap.scheduled_time_label, class: "nowrap"},
              {header: "Confirmado", content: render_to_string(
                partial: 'clinic_management/services/confirmation_toggle',
                locals: { appointment: ap }
              )},
              {header: "Observações", content: render_to_string(partial: "clinic_management/shared/appointment_comments", locals: { appointment: ap, message: "" }), id: "appointment-comments-#{ap.id}"},
              {  
                header: "Telefone", 
                content: render_to_string(
                  partial: "clinic_management/leads/phone_with_message_tracking", 
                  locals: { lead: lead, appointment: ap }
                ).html_safe,
                class: "text-blue-500 hover:text-blue-700 nowrap"
              },          
              {header: "Receita", content: prescription_link(ap), class: "nowrap"},
              {header: "Ação", content: set_appointment_button(ap), id: "set-attendance-button-#{ap.id}", class: "pt-2 pb-0 nowrap" },          
              {header: "Ficha de cliente da ótica", content: set_conversion_link(lead), class: "text-purple-500 nowrap"},
              {header: "Mensagem", content: generate_message_content(lead, ap), id: "whatsapp-link-#{lead.id.to_s}"},
              {header: "Mensagens enviadas:", content: helpers.format_appointment_messages_sent(ap&.messages_sent), id: "messages-sent-#{ap.id.to_s}"}
            ]
          end
        end.compact # remove any nil entries resulting from next unless
      end

      def set_appointment_button(ap)
        if ap.attendance.present? || ap.status == "remarcado" || ap.service.date > Date.current
          "--"
        else
          helpers.button_to('Marcar como presente', set_attendance_appointment_path(ap), method: :patch, remote: true, class: "py-2 px-4 bg-blue-500 text-white rounded hover:bg-blue-700")
        end
      end

      def generate_message_content(lead, appointment)
        render_to_string(
          partial: "clinic_management/lead_messages/lead_message_form",
          locals: { lead: lead, appointment: appointment }
        )
      end

      def set_conversion_link(lead)
        render_to_string(
          partial: "shared/lead_customer_conversion_link",
          locals: { lead: lead }
        ).html_safe
      end

      def new_settings
        # ESSENTIAL: Defaults must match GeneralHelper#format_number ("0.00") so f.select opens on neutral values.
        @prescription = @appointment.build_prescription(
          sphere_right: "0.00",
          sphere_left: "0.00",
          cylinder_right: "0.00",
          cylinder_left: "0.00",
          axis_right: "0",
          axis_left: "0",
          add_right: "0.00",
          add_left: "0.00"
        )
        @service = @appointment.service
        @patients = @service.appointments.joins(:invitation).pluck('clinic_management_invitations.patient_name')
      end

      def prescription_link(ap)
        if ap.prescription.present?
          helpers.link_to("Ver receita", show_today_appointment_prescription_path(ap, ap.prescription), class: "text-white bg-indigo-500 hover:bg-indigo-600 px-4 py-2 rounded")
        else
          helpers.link_to("Lançar receita", new_today_appointment_prescriptions_path(ap), class: "bg-blue-600 hover:bg-blue-800 text-white py-2 px-4 rounded")
        end
      end

      def set_appointment
        @appointment = Appointment.find(params[:appointment_id])
      end

      def prescription_params
        params.require(:prescription).permit(:sphere_right, :sphere_left, :cylinder_right, :cylinder_left, :axis_right, :axis_left, :add_right, :add_left, :comment)
      end
    end
  end
