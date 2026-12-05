# frozen_string_literal: true

module ClinicManagement
  # ESSENTIAL: Evolution downloads the PDF without the operator's session.
  # Grant access to exactly one prescription, for a short time, not to the clinic.
  class PrescriptionPdfAccess
    PURPOSE = "clinic-prescription-whatsapp-pdf"
    TTL = 30.minutes

    def self.generate(prescription:, account:)
      verifier.generate(
        { "appointment_id" => prescription.appointment_id, "prescription_id" => prescription.id, "account_id" => account.id },
        purpose: PURPOSE, expires_in: TTL
      )
    end

    # Returns the signed account ID only for an exact, unexpired document link.
    def self.account_id(token:, appointment_id:, prescription_id:)
      return unless token.is_a?(String) && token.present? && token.bytesize <= 2048

      payload = verifier.verified(token, purpose: PURPOSE)
      return unless payload.is_a?(Hash)
      return unless payload["appointment_id"].to_s == appointment_id.to_s &&
                    payload["prescription_id"].to_s == prescription_id.to_s

      payload["account_id"]
    end

    def self.verifier
      Rails.application.message_verifier(PURPOSE)
    end
    private_class_method :verifier
  end
end
