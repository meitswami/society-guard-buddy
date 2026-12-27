import { Link } from "react-router-dom";
import { LegalPageLayout } from "@/components/LegalPageLayout";

const linkClass = "text-primary underline underline-offset-4 hover:text-primary/90";

const RefundPolicyPage = () => {
  return (
    <LegalPageLayout title="Refund and Cancellation Policy">
      <div className="space-y-6 text-sm leading-relaxed text-muted-foreground">
        <p className="text-foreground">
          <strong className="font-medium text-foreground">Last updated:</strong> December 27, 2026
        </p>
        <p>
          This policy covers the ₹8,500 payment for registering a new society on Kutumbika, provided by
          BrandZaha. It is the only payment BrandZaha takes on this website.
        </p>

        <section className="space-y-3">
          <h2 className="text-base font-semibold text-foreground">1. Refunds</h2>
          <ul className="list-disc space-y-2 pl-5">
            <li>You get a full refund if you ask for it within 7 days of the payment.</li>
            <li>You also get a full refund if you paid and we could not set up your society.</li>
            <li>In all other cases, the payment is not refundable after 7 days.</li>
          </ul>
        </section>

        <section className="space-y-3">
          <h2 className="text-base font-semibold text-foreground">2. Cancellation</h2>
          <p>
            You can cancel a registration at any time before you pay, and nothing is charged. To cancel after
            paying, ask for a refund as described below. When a payment is refunded, the society&apos;s access to
            Kutumbika is closed.
          </p>
        </section>

        <section className="space-y-3">
          <h2 className="text-base font-semibold text-foreground">3. How to ask for a refund</h2>
          <p>
            Contact us by email or phone using the details on our{" "}
            <Link to="/contact" className={linkClass}>
              Contact
            </Link>{" "}
            page. Include the society name, the phone number used for the registration and the date of the payment.
          </p>
          <p>
            We send refunds to the original payment method. The time until the money arrives depends on your bank or
            payment provider.
          </p>
        </section>

        <section className="space-y-3">
          <h2 className="text-base font-semibold text-foreground">4. Payments to your society</h2>
          <p>
            Maintenance and other dues recorded in Kutumbika are paid to your society, not to BrandZaha. Please ask
            your society&apos;s committee about refunds of those payments.
          </p>
        </section>

        <p>
          See also our{" "}
          <Link to="/terms" className={linkClass}>
            Terms of Service
          </Link>
          .
        </p>
      </div>
    </LegalPageLayout>
  );
};

export default RefundPolicyPage;
