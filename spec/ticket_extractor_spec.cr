require "./helper"

module AISupportAgent
  describe TicketExtractor do
    it "reads ids, hosts, integrations and an environment out of ticket text" do
      ticket = SupportTicket.new(
        reference: "SD-1",
        summary: "AAD Sync Module Error in PPE",
        description: "The AAD sync module (mod-KZFTybzS9G in sys-KD7-LDBmSS) is throwing an error.\nSee https://myoffice.suncorp.com.au/backoffice/#/modules/mod-KZFTybzS9G\nError: undefined method from_domain (runtime error)"
      )

      extraction = TicketExtractor.deterministic(ticket)

      extraction.module_ids.should eq ["mod-KZFTybzS9G"]
      extraction.system_ids.should eq ["sys-KD7-LDBmSS"]
      extraction.hosts.should eq ["myoffice.suncorp.com.au"]
      extraction.environment.should eq "ppe"
      extraction.modules.map(&.downcase).should contain "azure ad"
      extraction.modules.map(&.downcase).should contain "aad sync"
      extraction.category.should eq "module"
      extraction.errors.any?(&.includes?("runtime error")).should be_true
      extraction.urgency.should eq "medium"
      extraction.method.should eq "deterministic"
    end

    it "keeps room names, zone ids and the environment from a summary and description" do
      ticket = SupportTicket.new(
        reference: "SD-2",
        summary: "Newly Added Room(QV1-Room 13.15) Not Reflected in Systems API's response",
        description: "Request url: https://myoffice.suncorp.com.au/api/engine/v2/systems?zone_id=zone-Hq~FYkh7au&limit=5000 in prod",
        priority: "Very High"
      )

      extraction = TicketExtractor.deterministic(ticket)

      extraction.systems.should contain "QV1-Room 13.15"
      extraction.systems.should contain "13.15"
      extraction.zone_ids.should eq ["zone-Hq~FYkh7au"]
      extraction.environment.should eq "production"
      extraction.urgency.should eq "critical"
    end
  end
end
