defmodule Raxol.Payments.TestSupport.PeerReadiness do
  @moduledoc false
  import ExUnit.Assertions
  alias Raxol.Payments.{Ramp, Ramps}

  def verify(intent, context) do
    assert {:ok, offers} = Ramps.discover(intent, context)
    assert %Ramp.Offer{} = offer = Enum.find(offers, &(&1.availability["state"] == "available"))

    assert {:ok, %Ramp.Preview{} = preview} =
             Ramps.preview(intent, offer.offer_id, offer.capability_revision, context)

    assert preview.offer_id == offer.offer_id
    assert preview.capability_revision == offer.capability_revision
    preview
  end
end
