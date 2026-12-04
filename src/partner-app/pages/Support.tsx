import { ArrowRight, Mail } from 'lucide-react'
import { PageHeader, Panel } from '../../merchant/ui/Primitives'
import { SUPPORT_EMAIL } from './words'

/**
 * Answers to what creators ask most, written to the rules KissMyApps runs on, and two ways to
 * get help: a question about a sale, which the brand answers, and an email to KissMyApps.
 */

const MISSING_SALE_EMAIL = `mailto:${SUPPORT_EMAIL}?subject=${encodeURIComponent(
  'Missing commission',
)}&body=${encodeURIComponent(
  [
    'Program:',
    'Date of the sale:',
    'Amount:',
    'Order or receipt number (if you have it):',
    'Which of your links or your promo code was used:',
    '',
  ].join('\n'),
)}`

const QUESTIONS: { question: string; answer: string }[] = [
  {
    question: 'How do I get credit for a sale?',
    answer:
      'Someone opens one of your links and buys within the program’s attribution window, which is on the program’s page. If they opened several creators’ links, the last one they clicked before buying gets the sale. A sale where the buyer types your promo code is yours, whatever link they opened.',
  },
  {
    question: 'Why is my commission pending?',
    answer:
      'Each program holds commission for a number of days, shown on its page, so a refund can still come back. Once the hold ends the commission is approved and counts toward your next payout.',
  },
  {
    question: 'What happens when a buyer gets a refund?',
    answer:
      'During the hold, the commission goes back to the brand. If the commission was already approved or paid, the same amount is taken from what you earn next.',
  },
  {
    question: 'When do I get paid?',
    answer:
      'KissMyApps sends payouts from your approved earnings, for all your programs together in each currency, once the total reaches the smallest payout shown on your Earnings page. Payouts go to your Stripe payout account, which you set up on the Earnings page.',
  },
  {
    question: 'How is my commission worked out?',
    answer:
      'On what the brand received for the sale, after tax and any app store fee. Open a sale on the Earnings page to see the amounts behind it.',
  },
  {
    question: 'Why does my link say paused?',
    answer:
      'The brand paused its program, or the money it set aside to pay creators ran out. Your link still opens their page, but sales and events are not credited until the program is running again.',
  },
]

export function SupportPage() {
  return (
    <div className="mc-page">
      <PageHeader title="Support" description="Answers to common questions, and how to reach us." />
      <div className="mc-grid">
        <div className="mc-span-8">
          <Panel id="pa-faq-title" title="Common questions" flush>
            <div className="pa-faq">
              {QUESTIONS.map((item) => (
                <details key={item.question}>
                  <summary>{item.question}</summary>
                  <p>{item.answer}</p>
                </details>
              ))}
            </div>
          </Panel>
        </div>
        <div className="mc-span-4 pa-stack">
          <Panel
            id="pa-missing-title"
            title="A sale is missing"
            description="Ask the brand about it from your Earnings page. Their answer shows there too."
          >
            <a className="mc-btn mc-btn-primary pa-self-start" href="#earnings">
              <span>Ask about a sale</span>
              <ArrowRight size={16} aria-hidden="true" />
            </a>
          </Panel>
          <Panel
            id="pa-contact-title"
            title="Email KissMyApps"
            description="For anything else, or if the brand has not answered."
          >
            <a className="mc-btn mc-btn-secondary pa-self-start" href={`mailto:${SUPPORT_EMAIL}`}>
              <Mail size={16} aria-hidden="true" />
              <span>{SUPPORT_EMAIL}</span>
            </a>
            <a className="mc-link pa-small" href={MISSING_SALE_EMAIL}>
              Email us about a missing sale
            </a>
          </Panel>
        </div>
      </div>
    </div>
  )
}
