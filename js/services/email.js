/**
 * EmailService — powered by EmailJS
 * Sends token confirmation notifications to patients via Email.
 */

const EmailService = {
    SERVICE_ID: 'Chetan@1200',
    TEMPLATE_ID: 'template_vt56ykl',
    PUBLIC_KEY: 'hZqL1DmptrqbgZ9p3',
    _initialized: false,
    _sentBookings: new Set(),

    init() {
        try {
            if (typeof emailjs === 'undefined') {
                console.warn('EmailService: EmailJS SDK not loaded yet.');
                return false;
            }
            if (!this.PUBLIC_KEY || this.PUBLIC_KEY === 'YOUR_PUBLIC_KEY') {
                console.warn('EmailService: Missing EmailJS Public Key.');
                return false;
            }
            if (!this._initialized) {
                emailjs.init({ publicKey: this.PUBLIC_KEY });
                this._initialized = true;
            }
            return true;
        } catch (err) {
            console.error('EmailService initialization failed:', err);
            return false;
        }
    },

    isValidEmail(email) {
        if (typeof email !== 'string') return false;
        return /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email.trim());
    },

    /**
     * Send token confirmation email notification
     * Returns { success: boolean, error?: string, status?: number }
     */
    async sendEmail(patientEmail, patientName, tokenNum, doctorName, hospName, bookingId = null) {
        const cleanEmail = (patientEmail || '').trim();
        const cleanName = (patientName || '').trim();
        const cleanDoc = (doctorName || '').trim();
        const cleanHosp = (hospName || '').trim();
        const cleanToken = tokenNum !== null && tokenNum !== undefined ? String(tokenNum).trim() : '';

        if (!this.isValidEmail(cleanEmail)) {
            return { success: false, error: 'Invalid patient email address.' };
        }

        if (!cleanName || !cleanToken || !cleanDoc || !cleanHosp) {
            return { success: false, error: 'Missing required email template parameters.' };
        }

        if (bookingId !== null && bookingId !== undefined) {
            const dedupeKey = String(bookingId);
            if (this._sentBookings.has(dedupeKey)) {
                console.warn('EmailService: Duplicate email prevented for booking ID:', dedupeKey);
                return { success: true, deduplicated: true };
            }
        }

        if (!this._initialized && !this.init()) {
            return { success: false, error: 'EmailJS SDK could not be initialized.' };
        }

        const templateParams = {
            patient_email: cleanEmail,
            patient_name: cleanName,
            token_number: cleanToken,
            doctor_name: cleanDoc,
            hospital_name: cleanHosp
        };

        try {
            const response = await emailjs.send(this.SERVICE_ID, this.TEMPLATE_ID, templateParams);
            if (bookingId !== null && bookingId !== undefined) {
                this._sentBookings.add(String(bookingId));
            }
            console.log('✅ Email sent successfully!', response.status, response.text);
            return { success: true, status: response.status };
        } catch (error) {
            const errMsg = error?.text || error?.message || 'Network or EmailJS delivery failure.';
            console.error('❌ Email failed to send:', errMsg);
            return { success: false, error: errMsg };
        }
    }
};

// Initialize on load if SDK is already present
EmailService.init();

// Expose globally
window.EmailService = EmailService;
window.SMSService = {
    async notifyTokenBooked(email, name, nextNum, docName, hospName, bookingId = null) {
        const res = await EmailService.sendEmail(email, name, nextNum, docName, hospName, bookingId);
        return Boolean(res && res.success);
    }
};
