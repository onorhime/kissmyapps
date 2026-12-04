import type { PartnerDataGateway } from '../../features/partner/api'
import { PartnerMarketplace } from '../../features/partner/marketplace/PartnerMarketplace'

/**
 * Every program a creator can join, and one program with its agreement, where they accept it
 * and get their link. The Marketplace keeps its own cards and agreement view; the partner
 * dashboard gives it the page frame.
 */
export function MarketplacePage({
  gateway,
  slug,
}: {
  gateway: PartnerDataGateway
  slug: string | null
}) {
  return (
    <div className="mc-page pa-marketplace">
      <PartnerMarketplace gateway={gateway} slug={slug} />
    </div>
  )
}
