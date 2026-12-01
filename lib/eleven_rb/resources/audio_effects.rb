# frozen_string_literal: true

module ElevenRb
  module Resources
    class AudioEffects < Base
      def catalog
        get('/audio-effects/catalog')
      end
    end
  end
end
